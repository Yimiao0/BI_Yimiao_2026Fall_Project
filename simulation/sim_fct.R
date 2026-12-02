# Functions for sim_main.R (simulation/simulation_plan.md).
#
# Design: control + 3 treatment arms, select 1 arm at the interim (Zhong et al.),
# with patient-level ORR and PFS generated jointly (responder-mixture model).
#
# Arm coding: 1 = control, 2..4 = treatments. Treatment index k = arm - 1.
# Test direction: lower one-sided. Cox z < qnorm(alpha) means treatment benefit.
#
# Helpers CPtoZ1, Z1toCP1, find_tstar and adjusted.p are copied from
# Chengxue_code/Rcodes/funcs.R, which is a local-only folder. The trial flow
# (interim, zones, event re-estimation, Simes + CHW) follows sim.trial() there.

suppressPackageStartupMessages(library(survival))

## ---- Section 1: parameters of the fitted arm-level model ----------------------

# theta_p and Var(theta_p) from Model 2 (observed ORR). tau comes from the
# random-effects meta-regression. Falls back to the values in the plan if the
# result files are missing.
load_arm_model <- function(coef_file = "results/modeling/model2_logmpfs_observed_coef.csv",
                           het_file = "results/modeling/model2_logmpfs_reml_heterogeneity.csv") {
  if (file.exists(coef_file)) {
    co <- read.csv(coef_file)
    theta_p <- co$estimate[co$term == "p"]
    se_theta_p <- co$std_error[co$term == "p"]
  } else {
    warning("Model 2 coefficient file not found; using theta_p = 1.34, SE = 0.22")
    theta_p <- 1.34; se_theta_p <- 0.22
  }
  if (file.exists(het_file)) {
    tau <- read.csv(het_file)$tau
  } else {
    warning("Heterogeneity file not found; using tau = 0.17")
    tau <- 0.17
  }
  list(theta_p = theta_p, var_theta_p = se_theta_p^2, tau = tau)
}

## ---- Section 2: true parameters per scenario ----------------------------------

# Responder-mixture PFS: non-responders have hazard h, responders kappa * h, and an arm's
# median m solves p exp(-kappa h m) + (1 - p) exp(-h m) = 0.5.

# Control arm: hazard h of non-responders for a given kappa (kappa_c, prespecified)
solve_h <- function(p, mpfs, kappa) {
  if (p == 0) return(log(2) / mpfs)
  f <- function(h) p * exp(-kappa * h * mpfs) + (1 - p) * exp(-h * mpfs) - 0.5
  uniroot(f, lower = 1e-10, upper = 50 * log(2) / (kappa * mpfs), tol = 1e-12)$root
}

# Treatment arm: kappa_j for a given non-responder hazard h (shared with control).
# Reachable medians with 0 < kappa_j <= 1 run from log(2)/h (responders no better than
# non-responders) up to log((1 - p)/(0.5 - p))/h for p < 0.5 (responders never progress).
solve_kappa <- function(p, mpfs, h) {
  f <- function(k) p * exp(-k * h * mpfs) + (1 - p) * exp(-h * mpfs) - 0.5
  if (abs(mpfs - log(2) / h) < 1e-10) return(1)  # p = 0 or median at the non-responder median
  if (p == 0 || f(0) <= 0 || f(1) > 0)
    stop(sprintf("mPFS %.2f not reachable with p = %.2f, h = %.3f and 0 < kappa <= 1 ", mpfs, p, h),
         sprintf("(range %.2f to %s)", log(2) / h,
                 if (p < 0.5) sprintf("%.2f", log((1 - p) / (0.5 - p)) / h) else "Inf"))
  uniroot(f, lower = 0, upper = 1, tol = 1e-12)$root
}

# p_c, mpfs_c: control arm. dp: ORR gains of the 3 treatment arms.
# All arms share the control's covariates x (incl. MOA), so x cancels.
# Common non-responder hazard: kappa_c (prespecified) gives h from the control arm; every
# arm shares that h, and each treatment arm's kappa_j is solved so its median is mPFS_j.
# pfs_effect = "model": log mPFS_j = log mPFS_c + theta_p dp_j + d_j
# pfs_effect = "none":  mPFS_j = mPFS_c (null for PFS)
make_truth <- function(p_c, mpfs_c, dp, d = rep(0, length(dp)),
                       pfs_effect = c("model", "none"), theta_p, kappa_c) {
  pfs_effect <- match.arg(pfs_effect)
  p <- c(p_c, p_c + dp)
  log_ratio <- if (pfs_effect == "model") theta_p * dp + d else rep(0, length(dp))
  mpfs <- c(mpfs_c, mpfs_c * exp(log_ratio))
  h <- solve_h(p_c, mpfs_c, kappa_c)
  kappa <- c(kappa_c, mapply(solve_kappa, p[-1], mpfs[-1], MoreArgs = list(h = h)))
  list(p = p, mpfs = mpfs, h = rep(h, length(p)), kappa = kappa, dp = dp, d = d,
       lambda = mpfs_c / mpfs[-1],                      # median-based HR (Zhong's lambda)
       best_arm = if (pfs_effect == "none") NA else which.max(mpfs[-1]))  # 1..3; NA under PFS null
}

# True effect as the average HR from a large-sample Cox fit (no censoring)
true_hr <- function(truth, n_per_arm = 1e5) {
  d <- gen_cohort(seq_along(truth$p), n_per_arm, truth)
  d$event <- 1
  unname(exp(coef(coxph(Surv(pfs, event) ~ factor(trt), data = d))))
}

## ---- Section 3: patient-level data --------------------------------------------

# Response and PFS for n_per_arm patients in each arm, no enrollment times
gen_cohort <- function(arms, n_per_arm, truth) {
  trt <- rep(arms, each = n_per_arm)
  resp <- rbinom(length(trt), 1, truth$p[trt])
  hazard <- truth$h[trt] * ifelse(resp == 1, truth$kappa[trt], 1)
  data.frame(trt = trt, resp = resp, pfs = rexp(length(trt), hazard))
}

# Stage 1: all arms, randomized order, uniform accrual at `accrate` patients/month
gen_stage1 <- function(n_per_arm, truth, accrate) {
  d <- gen_cohort(seq_along(truth$p), n_per_arm, truth)
  d <- d[sample.int(nrow(d)), ]
  d$a <- runif(nrow(d)) * nrow(d) / accrate
  d$asurv <- d$a + d$pfs
  d
}

# Per-arm patient pools for stage 2 (common random numbers across designs).
# u gives the uniform accrual position.
gen_pools <- function(n_pool, truth) {
  lapply(seq_along(truth$p), function(k) {
    d <- gen_cohort(k, n_pool, truth)
    d$u <- runif(n_pool)
    d
  })
}

# Two-arm cohort (control + arm) from the pools: first n patients of each,
# enrolled uniformly from t0 at `accrate` patients/month
cohort_from_pools <- function(pools, arm, n, t0, accrate) {
  d <- rbind(pools[[1]][seq_len(n), ], pools[[arm]][seq_len(n), ])
  d$a <- t0 + d$u * (2 * n / accrate)
  d$asurv <- d$a + d$pfs
  d$u <- NULL
  d
}

# Data at calendar time `time`: enrolled before it, administratively censored at it
censor_at <- function(d, time) {
  d <- d[d$a < time, , drop = FALSE]
  d$event <- as.integer(d$asurv <= time)
  d$event_time <- pmin(d$pfs, time - d$a)   # PFS time or censoring time, from enrollment
  d
}

# Calendar time of the k-th PFS event among the given arms (no dropout, so every
# patient has an event eventually). Uses the last event if fewer than k.
kth_event_time <- function(d, arms, k) {
  x <- sort(d$asurv[d$trt %in% arms])
  if (length(x) >= k) x[k] else max(x)
}

## ---- Section 4: interim statistics --------------------------------------------

# Cox fit, treatment vs control (arm 1 is the reference level)
cox_z <- function(d) {
  s <- summary(coxph(Surv(event_time, event) ~ factor(trt), data = d))$coefficients
  list(z = unname(s[, "z"]), hr = unname(s[, "exp(coef)"]))
}

# Observed ORR difference vs control and its SE, among patients at the interim
interim_orr <- function(d, n_arm) {
  n <- tabulate(d$trt, nbins = n_arm)
  r <- tabulate(d$trt[d$resp == 1], nbins = n_arm)
  ph <- r / n
  list(p_hat = ph, n = n,
       dp_hat = ph[-1] - ph[1],
       se_dp = sqrt(ph[-1] * (1 - ph[-1]) / n[-1] + ph[1] * (1 - ph[1]) / n[1]))
}

## ---- Section 5: surrogate prediction ------------------------------------------

# Ours: predicted log HR = -theta_p * dp_hat (exponential approximation).
# sd is the SD of z implied by V = theta_p^2 SE^2 + dp_hat^2 Var(theta_p).
z_pred_ours <- function(dp_hat, se_dp, theta_p, var_theta_p, m1) {
  V <- theta_p^2 * se_dp^2 + dp_hat^2 * var_theta_p
  list(z = -theta_p * dp_hat * sqrt(m1 / 4), sd = sqrt(V * m1 / 4))
}

# rho for Zhong's benchmark, estimated from our own generator: the within-trial
# correlation between the interim Cox/log-rank z (control vs arm k) and the observed
# ORR difference, over n_rep simulated interims. Zhong et al. define rho as the
# correlation between the risk difference and the log-rank statistic and assume one
# value for all arms, so the three per-arm correlations are averaged.
estimate_rho <- function(truth, par, n_rep = 2000) {
  n_arm <- length(truth$p)
  r <- t(vapply(seq_len(n_rep), function(i) {
    s1 <- gen_stage1(par$n1, truth, par$accrate)
    ia_pool <- sapply(2:n_arm, function(j) kth_event_time(s1, c(1, j), par$m1))
    dint <- censor_at(s1, if (par$cond == "min") min(ia_pool) else max(ia_pool))
    c(cox_z(dint)$z, interim_orr(dint, n_arm)$dp_hat)
  }, numeric(2 * (n_arm - 1))))
  k <- n_arm - 1
  by_arm <- sapply(seq_len(k), function(j) cor(r[, j], r[, k + j]))
  list(rho = mean(by_arm), by_arm = by_arm)
}

# Zhong naive: drawn from a normal around the true log HR (riskdiff.hat = riskdiff + phi).
# New function wrapping the zhrprd line of Zhong's sim.trial() (funcs.R, line 241).
z_pred_zhong <- function(lambda, m1, corr, phi = 0) {
  rnorm(length(lambda), log(lambda) * sqrt(m1 / 4) + corr * phi, sqrt(1 - corr^2))
}

## ---- Zhong helpers ---------------------------------------------------------------
## ---------------------------------------------------------------------------------
## COPIED FROM ZHONG'S CODE (Chengxue_code/Rcodes/funcs.R), logic unchanged:
##   CPtoZ1, Z1toCP1, find_tstar, adjusted.p
## ---------------------------------------------------------------------------------

CPtoZ1 <- function(cp, zalpha, t) {
  zalpha * sqrt(t) - qnorm(cp) * sqrt(t * (1 - t))
}

Z1toCP1 <- function(z1, z1w, zalpha, t) {
  pnorm(-(z1 * sqrt(t) - zalpha) / sqrt(1 - t) - z1w * sqrt((1 - t) / t))
}

find_tstar <- function(z1, z1w, zalpha, beta, t, nmax_over_n) {
  n2tildprim_over_n2 <- t / z1^2 * ((zalpha - z1 * sqrt(t)) / sqrt(1 - t) - qnorm(1 - beta))^2
  n2prim_over_n2 <- n2tildprim_over_n2 + t
  n2star_over_n2 <- pmax(pmin(n2prim_over_n2, nmax_over_n), 1)
  t / n2star_over_n2
}

# Simes-adjusted stage-1 p-values for the hypotheses containing the selected arm
adjusted.p <- function(p.values, arm) {
  q.1 <- p.values[1]; q.2 <- p.values[2]; q.3 <- p.values[3]
  q.12 <- min(min(p.values[1:2]) * 2, max(p.values[1:2]))
  q.13 <- min(min(p.values[-2]) * 2, max(p.values[-2]))
  q.23 <- min(min(p.values[-1]) * 2, max(p.values[-1]))
  q.123 <- min(min(p.values) * 3, median(p.values) * 3 / 2, max(p.values))
  switch(arm,
         c(q.1, q.12, q.13, q.123),
         c(q.2, q.12, q.23, q.123),
         c(q.3, q.23, q.13, q.123))
}

## ---------------------------------------------------------------------------------
## END OF CODE COPIED FROM ZHONG
## ---------------------------------------------------------------------------------

## ---- Interim decision ------------------------------------------------------------
## New functions; they wrap logic written inline in Zhong's sim.trial()
## (the wt switch for ts_w1 and the zone if/else).

# Combined statistic (wt = 0 none, 1 linear, 2 harmonic) and conditional power
cond_power <- function(z1, zp, t, zalpha, wt) {
  zw <- switch(as.character(wt),
               "0" = z1,
               "1" = z1 * t + zp * (1 - t),
               "2" = z1 * zp / (z1 * t + zp * (1 - t)),
               stop("wt must be 0, 1 or 2"))
  list(cp = Z1toCP1(z1, zw, zalpha, t), zw = zw)
}

assign_zone <- function(cp, par) {
  if (cp < par$gamma1) "Fut"
  else if (cp < par$gamma2) "Unfav"
  else if (cp < 1 - par$beta) "Prom"
  else "Fav"
}

## ---- Section 6: one adaptive design, given the stage-1 data -------------------

run_adaptive <- function(s1, IAtime, dint, z1, zp, wt, pools, par) {
  t <- par$m1 / (par$m1 + par$m2)
  zalpha <- qnorm(par$alpha)
  cw <- cond_power(z1, zp, t, zalpha, wt)
  sel <- which.max(cw$cp)
  arm <- sel + 1
  zone <- assign_zone(cw$cp[sel], par)

  out <- list(sel = sel, cp = cw$cp[sel], zone = zone, reject = FALSE,
              events = sum(dint$event), N = nrow(dint), duration = IAtime,
              m2_used = NA_real_, hr_final = NA_real_)
  if (zone == "Fut") return(out)

  # Event target for stage 2
  m2_target <- par$m2
  if (zone == "Prom") {
    tstar <- find_tstar(z1[sel], cw$zw[sel], zalpha, par$beta, t,
                        par$m_max / (par$m1 + par$m1_tilda + par$m2))
    m2_target <- round((par$m1 + par$m1_tilda + par$m2) * t / tstar) - par$m1 - par$m1_tilda
  }

  # Stage-1 patients (all arms) followed to m1 + m1_tilda events in control + selected
  s1_ia <- s1[s1$a < IAtime, ]
  aF1 <- kth_event_time(s1_ia, c(1, arm), par$m1 + par$m1_tilda)
  data.s1 <- censor_at(s1_ia, aF1)

  # Stage-2 patients: control + selected arm, followed to m2_target events
  n_s2 <- par$n_max - sum(dint$trt == arm)
  s2 <- cohort_from_pools(pools, arm, n_s2, IAtime, par$accrate)
  m2_target <- min(m2_target, nrow(s2))
  aF2 <- kth_event_time(s2, c(1, arm), m2_target)
  data.s2 <- censor_at(s2, aF2)

  # Simes (stage 1) + CHW combination; reject if all intersection hypotheses rejected
  adj1 <- adjusted.p(pnorm(cox_z(data.s1)$z), sel)
  p2 <- pnorm(cox_z(data.s2)$z)
  zchw <- qnorm(adj1) * sqrt(t) + qnorm(p2) * sqrt(1 - t)

  final <- rbind(data.s1[data.s1$trt %in% c(1, arm), names(data.s2)], data.s2)
  out$reject <- all(zchw < zalpha)
  out$events <- sum(data.s1$event) + sum(data.s2$event)
  out$N <- nrow(s1_ia) + nrow(data.s2)
  out$duration <- max(aF1, aF2)
  out$m2_used <- m2_target
  out$hr_final <- cox_z(final)$hr
  out
}

## ---- One replicate: stage 1, interim, then every design on the same patients --

one_replicate <- function(truth, par, designs, model) {
  n_arm <- length(truth$p)
  repeat {  # as sim.trial: redraw if any interim HR is outside (0.1, 10)
    s1 <- gen_stage1(par$n1, truth, par$accrate)
    ia_pool <- sapply(2:n_arm, function(j) kth_event_time(s1, c(1, j), par$m1))
    IAtime <- if (par$cond == "min") min(ia_pool) else max(ia_pool)
    dint <- censor_at(s1, IAtime)
    cz <- cox_z(dint)
    if (all(is.finite(cz$hr)) && all(cz$hr > 0.1 & cz$hr < 10)) break
  }

  orr <- interim_orr(dint, n_arm)
  zp_ours <- z_pred_ours(orr$dp_hat, orr$se_dp, model$theta_p, model$var_theta_p, par$m1)
  zp_zhong <- z_pred_zhong(truth$lambda, par$m1, par$corr, par$phi)
  pools <- gen_pools(par$n_max, truth)

  adaptive <- do.call(rbind, lapply(seq_len(nrow(designs)), function(i) {
    zp <- switch(designs$surrogate[i], none = cz$z, zhong = zp_zhong, ours = zp_ours$z)
    r <- run_adaptive(s1, IAtime, dint, cz$z, zp, designs$wt[i], pools, par)
    data.frame(design = designs$design[i], sel = r$sel, cp = r$cp, zone = r$zone,
               reject = r$reject, events = r$events, N = r$N, duration = r$duration,
               m2_used = r$m2_used, hr_final = r$hr_final,
               z1_sel = cz$z[r$sel], zp_sel = zp[r$sel], stringsAsFactors = FALSE)
  }))

  interim <- data.frame(IAtime = IAtime, N_ia = nrow(dint),
                        t(setNames(cz$z, paste0("z1_", 1:3))),
                        t(setNames(orr$dp_hat, paste0("dp_hat_", 1:3))),
                        t(setNames(zp_ours$z, paste0("zp_ours_", 1:3))),
                        t(setNames(zp_ours$sd, paste0("zp_ours_sd_", 1:3))),
                        t(setNames(zp_zhong, paste0("zp_zhong_", 1:3))))
  list(adaptive = adaptive, interim = interim)
}

## ---- Run one cell (setting x scenario x kappa) ---------------------------------

run_cell <- function(truth, par, designs, model, n_iter, n_cores = 1) {
  reps <- if (n_cores > 1 && .Platform$OS.type == "unix") {
    parallel::mclapply(seq_len(n_iter), function(i) one_replicate(truth, par, designs, model),
                       mc.cores = n_cores, mc.set.seed = TRUE)
  } else {
    lapply(seq_len(n_iter), function(i) one_replicate(truth, par, designs, model))
  }
  bad <- vapply(reps, inherits, logical(1), "try-error")
  if (any(bad)) stop("Replicate failed: ", as.character(reps[[which(bad)[1]]]))
  stack <- function(part) {
    out <- do.call(rbind, lapply(seq_along(reps), function(i) cbind(iter = i, reps[[i]][[part]])))
    rownames(out) <- NULL
    out
  }
  list(adaptive = stack("adaptive"), interim = stack("interim"))
}

## ---- Section 7: metrics ---------------------------------------------------------

summarize_cell <- function(res, truth, par) {
  ad <- res$adaptive
  zones <- c("Fut", "Unfav", "Prom", "Fav")
  log_hr_true <- log(truth$hr_true)

  adaptive <- do.call(rbind, lapply(split(ad, factor(ad$design, levels = unique(ad$design))), function(x) {
    go <- x$zone != "Fut"
    data.frame(
      design = x$design[1],
      reject = mean(x$reject),
      sel_1 = mean(x$sel == 1), sel_2 = mean(x$sel == 2), sel_3 = mean(x$sel == 3),
      correct_sel = if (is.na(truth$best_arm)) NA else mean(x$sel == truth$best_arm),
      correct_sel_continue = if (is.na(truth$best_arm)) NA else mean(x$sel == truth$best_arm & go),
      t(setNames(sapply(zones, function(z) mean(x$zone == z)), paste0("zone_", zones))),
      mean_events = mean(x$events), mean_N = mean(x$N), mean_duration = mean(x$duration),
      mean_m2_prom = if (any(x$zone == "Prom")) mean(x$m2_used[x$zone == "Prom"]) else NA,
      bias_log_hr = if (any(go)) mean(log(x$hr_final[go]) - log_hr_true[x$sel[go]]) else NA,
      mean_zp_sel = mean(x$zp_sel),
      stringsAsFactors = FALSE)
  }))

  it <- res$interim
  interim <- data.frame(
    mean_IAtime = mean(it$IAtime), mean_N_ia = mean(it$N_ia),
    t(setNames(colMeans(it[, paste0("dp_hat_", 1:3)]), paste0("mean_dp_hat_", 1:3))),
    t(setNames(colMeans(it[, paste0("z1_", 1:3)]), paste0("mean_z1_", 1:3))),
    t(setNames(colMeans(it[, paste0("zp_ours_", 1:3)]), paste0("mean_zp_ours_", 1:3))),
    t(setNames(colMeans(it[, paste0("zp_ours_sd_", 1:3)]), paste0("mean_zp_ours_sd_", 1:3))),
    t(setNames(colMeans(it[, paste0("zp_zhong_", 1:3)]), paste0("mean_zp_zhong_", 1:3))))

  list(adaptive = adaptive, interim = interim)
}
