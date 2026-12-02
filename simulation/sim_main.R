# Simulation for scenarios S0.1, S0.2, S1 and S2 (simulation/simulation_plan.md).
#
#   S0.1 global null:              dp = 0, 0, 0;        mPFS_j = mPFS_c
#   S0.2 surrogate-misleading null: dp = .05, .10, .15;  mPFS_j = mPFS_c
#   S1   consistent surrogate:      dp = .05, .10, .15;  model, d_j = 0
#   S2   imperfect surrogate:       dp = .05, .10, .15;  model + d_j = (-tau, -tau/2, +tau)
#   "model": log mPFS_j = log mPFS_c + theta_p dp_j + d_j. All arms are assumed to share the
#   control's covariates x, including MOA, so x cancels (no MOA term for now).
#
# Each scenario is run in the 1L platinum-chemo control setting (2L docetaxel is on hold)
# and for two control-arm responder hazard ratios kappa_c (0.3, 0.5). Non-responders have the
# same hazard h in every arm (set by the control arm); each treatment arm's responder hazard
# ratio kappa_j is solved so its median equals mPFS_j (sim_fct.R, make_truth).
#
# Designs compared on the same patients within each replicate:
#   no_surrogate (wt = 0), zhong (naive zhrprd, wt = 1), ours (real-data surrogate, wt = 1).
#
# Run from the project root:  Rscript simulation/sim_main.R
# Output: simulation/results/sim_raw_<cell>.rds   per-replicate results
#         simulation/results/sim_summary_adaptive.csv
#         simulation/results/sim_summary_interim.csv
#         simulation/results/sim_truth.csv

source("simulation/sim_fct.R")

OUT_DIR <- "simulation/results"
dir.create(OUT_DIR, recursive = TRUE, showWarnings = FALSE)

## ---- Run controls --------------------------------------------------------------

N_ITER <- 1000                                    # replicates per simulation study
N_RHO <- 2000                                     # simulated interims to estimate rho per cell
N_CORES <- 2
SEED <- 2026

## ---- Arm-level model (Section 1) -----------------------------------------------

model <- load_arm_model()
cat(sprintf("theta_p = %.3f (SE %.3f), tau = %.3f\n",
            model$theta_p, sqrt(model$var_theta_p), model$tau))

## ---- Design parameters (Zhong, Chengxue_code/Rcodes/cases.R) -------------------

par <- list(
  n_arm = 4,
  n1 = 100,                 # stage-1 patients per arm (paper 80; Zhong's sim.trial hard-coded 100)
  n2 = 140,                # stage-2 patients per arm in the paper (not used directly)
  n_max = 220,             # max patients per arm (selected arm and control), = n1 + n2
  m1 = 40,                 # events in control + treatment at the interim
  m1_tilda = 30,           # additional stage-1 events for the final analysis
  m2 = 120,                # planned stage-2 events
  m_max = 240,             # max total events after re-estimation
  accrate = 15,            # patients per month
  alpha = 0.025, beta = 0.1,
  gamma1 = 0.05,           # CP futility bound (paper Table 1; Zhong's code: futility)
  gamma2 = 0.5,            # CP lower bound of promising zone (paper Table 1; Zhong's code: delta.u)
  cond = "max",            # interim when every pair has m1 events
  corr = NA,               # Zhong benchmark rho: estimated per cell (estimate_rho), not -0.6
  phi = 0                  # Zhong benchmark prediction bias
)

designs <- data.frame(
  design = c("no_surrogate", "zhong", "ours"),
  surrogate = c("none", "zhong", "ours"),
  wt = c(0, 1, 1),
  stringsAsFactors = FALSE
)

## ---- Control settings and scenarios (Section 2) ---------------------------------

settings <- list(
  # "2L_docetaxel" = list(p_c = 0.10, mpfs_c = 3.0),   # on hold: first-line only for now
  "1L_platinum"  = list(p_c = 0.25, mpfs_c = 5.5)
)

tau <- model$tau
scenarios <- list(
  "S0.1" = list(dp = c(0, 0, 0),         d = c(0, 0, 0),              pfs_effect = "none"),
  "S0.2" = list(dp = c(0.05, 0.10, 0.15), d = c(0, 0, 0),              pfs_effect = "none"),
  "S1"   = list(dp = c(0.05, 0.10, 0.15), d = c(0, 0, 0),              pfs_effect = "model"),
  "S2"   = list(dp = c(0.05, 0.10, 0.15), d = c(-tau, -tau / 2, tau),  pfs_effect = "model")
)

kappas <- c(0.3, 0.5)                             # kappa_c: responder HR in the control arm

## ---- Run --------------------------------------------------------------------------

RNGkind("L'Ecuyer-CMRG")
grid <- expand.grid(setting = names(settings), scenario = names(scenarios), kappa = kappas,
                    stringsAsFactors = FALSE)

sum_adaptive <- sum_interim <- truth_tbl <- list()

for (g in seq_len(nrow(grid))) {
  st <- settings[[grid$setting[g]]]
  sc <- scenarios[[grid$scenario[g]]]
  kappa <- grid$kappa[g]
  cell <- sprintf("%s_%s_kappa%.1f", grid$setting[g], grid$scenario[g], kappa)
  set.seed(SEED + g)

  truth <- make_truth(st$p_c, st$mpfs_c, sc$dp, sc$d, sc$pfs_effect, model$theta_p,
                      kappa_c = kappa)
  truth$hr_true <- true_hr(truth)

  t0 <- Sys.time()
  rho <- estimate_rho(truth, par, N_RHO)
  par_cell <- par
  par_cell$corr <- rho$rho
  res <- run_cell(truth, par_cell, designs, model, N_ITER, N_CORES)
  saveRDS(list(truth = truth, par = par_cell, rho = rho, designs = designs, model = model, res = res),
          file.path(OUT_DIR, paste0("sim_raw_", cell, ".rds")))

  s <- summarize_cell(res, truth, par_cell)
  key <- data.frame(setting = grid$setting[g], scenario = grid$scenario[g], kappa = kappa,
                    rho = rho$rho)
  sum_adaptive[[g]] <- cbind(key, s$adaptive)
  sum_interim[[g]] <- cbind(key, s$interim)
  truth_tbl[[g]] <- cbind(key, arm = 0:3, p = truth$p, mpfs = truth$mpfs,
                          median_ratio = truth$mpfs / truth$mpfs[1],
                          hr_cox = c(1, truth$hr_true), d = c(0, truth$d), h = truth$h,
                          kappa_j = truth$kappa)

  cat(sprintf("[%d/%d] %s done in %.1f min; rho = %.2f (arms: %s)\n", g, nrow(grid), cell,
              as.numeric(difftime(Sys.time(), t0, units = "mins")), rho$rho,
              paste(sprintf("%.2f", rho$by_arm), collapse = ", ")))
  print(s$adaptive[, c("design", "reject", "correct_sel", "zone_Fut", "zone_Prom",
                       "mean_events", "mean_duration")], digits = 3, row.names = FALSE)
}

write.csv(do.call(rbind, sum_adaptive), file.path(OUT_DIR, "sim_summary_adaptive.csv"), row.names = FALSE)
write.csv(do.call(rbind, sum_interim), file.path(OUT_DIR, "sim_summary_interim.csv"), row.names = FALSE)
write.csv(do.call(rbind, truth_tbl), file.path(OUT_DIR, "sim_truth.csv"), row.names = FALSE)
cat("Summaries written to", OUT_DIR, "\n")
