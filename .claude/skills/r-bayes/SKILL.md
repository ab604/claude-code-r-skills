---
name: r-bayes
description: Patterns for Bayesian inference in R using brms with the stanli Stan backend, including multilevel models, DAG validation, and marginal effects. Use when performing Bayesian analysis.
---

## Core Packages

```r
library(brms)
library(dagitty)
library(ggdag)
library(marginaleffects)
library(tidybayes)
library(bayesplot)
```

## Stan Backend: stanli

Use [stanli](https://github.com/seantalts/stanli) as the Stan backend, not
cmdstanr or rstan. stanli interprets Stan models over precompiled stan-math
kernels, so there is **no C++ toolchain and no compile step**: a brms model is
ready to sample in milliseconds instead of minutes.

```r
# Once per machine (stanli is on R-universe, not CRAN)
install.packages("stanli", repos = c("https://seantalts.r-universe.dev",
                                     "https://cloud.r-project.org"))
stanli::stanli_install()  # downloads the runtime (~30 MB); rerun after upgrading stanli
stanli::stanli_available()  # TRUE when ready
```

- brms >= 2.24 supports it natively: `brm(..., backend = "stanli")`
- Set it once per project with `options(brms.backend = "stanli")`
- `update()`, `loo()`, `pp_check()`, `prior_draws()` and `file =` caching all work

Raw Stan models (outside brms):

```r
library(stanli)
m <- stanli_model(file = "model.stan", data = stan_data)
fit <- sample_model(m, chains = 4, seed = 1)
summary(fit)          # stansummary-style table: R-hat, bulk/tail ESS, MCSE
stanli_diagnose(fit)  # divergences, treedepth, E-BFMI, R-hat, ESS
draws <- as_draws_array(fit)  # posterior::draws_array for bayesplot/tidybayes

# Porting existing cmdstanr code: same arguments, same $draws()/$summary()
fit <- cstan_model(code)$sample(data = stan_data, chains = 4, seed = 1)
```

Limits to know (from the stanli README):

- `optimize_model()` returns the penalized MLE by default, as CmdStan does
  (`jacobian = FALSE`). Before stanli 0.36.0 it always included the Jacobian,
  which changes the estimate of any constrained parameter, such as `sigma`:
  check `packageVersion("stanli")`. `laplace_model()` defaults to
  `jacobian = TRUE`
- `pathfinder_model()` is single-path only
- Standalone generated quantities over an earlier fit are not available
- Approximations (ADVI, Pathfinder, Laplace) are not checked against the
  posterior: compare with `sample_model()` before relying on one
- Models compiled inside other packages (rstanarm, prophet) do not use stanli

## Directed Acyclic Graphs (DAGs)

Prior to causal inference, create and validate DAGs with dagitty and ggdag.

### Define DAG Structure

```r
dag <- dagitty('
dag {
  # Node positions for visualization
  exposure [pos="0,1"]
  mediator [pos="1,1"]
  outcome [pos="2,1"]
  confounder [pos="1,0"]

  # Edges (arrows)
  confounder -> exposure
  confounder -> outcome
  exposure -> mediator
  mediator -> outcome
  exposure -> outcome
}
')
```

### Identify Adjustment Sets

```r
# Names must match DAG nodes exactly
# For direct effect
adjustmentSets(dag, exposure = "exposure", outcome = "outcome", effect = "direct")

# For total effect
adjustmentSets(dag, exposure = "exposure", outcome = "outcome", effect = "total")
```

### Check DAG Against Data

A DAG cannot be confirmed by data, only contradicted. Each implied conditional
independence is a testable prediction; look for predictions the data clearly
violate.

```r
# Implied conditional independencies (the DAG's testable predictions)
implied_cis <- impliedConditionalIndependencies(dag)

# Choose the test type to match the data:
#   "cis"       linear-Gaussian (continuous variables)
#   "cis.loess" nonparametric, continuous with nonlinear relations
#   "cis.chisq" categorical variables
ci_results <- localTests(dag, data = analysis_data, type = "cis")

# Read the estimates and intervals, not a pass/fail count of p-values:
# a CI that excludes zero with a non-trivial estimate is evidence against the DAG
ci_results |>
  tibble::rownames_to_column("implication") |>
  dplyr::arrange(dplyr::desc(abs(estimate)))

plotLocalTestResults(ci_results)
```

Do not summarise this as "% of CIs with p > 0.05": failing to reject is not
support, and the share depends on sample size as much as on the DAG.

### Visualize DAG

```r
dag_tidy <- tidy_dagitty(dag)

ggplot(dag_tidy, aes(x = x, y = y, xend = xend, yend = yend)) +
  geom_dag_edges(edge_colour = "grey50") +
  geom_dag_point(size = 20) +
  geom_dag_text(size = 3.5, color = "black") +
  theme_dag() +
  labs(title = "Causal DAG")
```

## Bayesian Regression with brms

### Standard Configuration

```r
options(mc.cores = 4, brms.backend = "stanli")

# Standard brms model call
model <- brm(
  formula = outcome ~ predictor1 + predictor2 + (1 | group_id),
  data = model_data,
  family = bernoulli(link = "logit"),  # For binary outcomes
  prior = priors,
  sample_prior = "yes",  # For prior-posterior comparison
  chains = 4,
  cores = 4,
  iter = 4000,
  warmup = 1000,
  control = list(
    adapt_delta = 0.95,
    max_treedepth = 15
  ),
  seed = 123,  # Set seed for reproducibility
  backend = "stanli",                 # No C++ toolchain or compile step
  file = "models/model_name",         # Cache the fitted model
  file_refit = "on_change"            # Only refit if formula/data change
)
```

### Priors

Store priors separately and define explicitly:

```r
priors <- c(
  prior(normal(0, 2), class = "Intercept"),
  prior(normal(0, 1), class = "b"),                    # Fixed effects
  prior(exponential(1), class = "sd")                  # Random effect SD
)

# Only for models with correlated effects, such as (1 + time | id): brm() stops
# if a prior matches no parameter
priors_slopes <- c(priors, prior(lkj(2), class = "cor"))

# Get default priors for a formula
get_prior(outcome ~ predictor + (1 | id), data = data, family = bernoulli())
```

### Common Families

```r
# Binary outcome
family = bernoulli(link = "logit")

# Count data
family = poisson(link = "log")
family = negbinomial(link = "log")

# Continuous
family = gaussian()
family = student()  # Robust to outliers

# Ordinal
family = cumulative(link = "logit")
```

## Multilevel Models

### Random Intercepts

```r
# Random intercept per participant
outcome ~ predictors + (1 | participant_id)
```

### Random Slopes

```r
# Random intercept and slope for time
outcome ~ time + predictors + (1 + time | participant_id)
```

### Crossed Random Effects

```r
# Participants nested in groups, items crossed
response ~ predictors + (1 | participant_id) + (1 | item_id)
```

## Within-Person Centering

For longitudinal data, separate between-person and within-person effects:

```r
# Create person-centered variables
model_data <- data |>
  mutate(
    # Between-person means (stable trait)
    predictor_mean = mean(predictor, na.rm = TRUE),

    # Within-person deviations (dynamic change)
    predictor_dev = predictor - predictor_mean,

    # Volatility (person-level SD)
    predictor_sd = sd(predictor, na.rm = TRUE),
    .by = participant_id
  ) |>
  # Standardize
  mutate(
    predictor_mean_z = scale(predictor_mean)[, 1],
    predictor_dev_z = scale(predictor_dev)[, 1]
  )

# Model with both components
model <- brm(
  outcome ~ predictor_mean_z + predictor_dev_z + (1 | participant_id),
  data = model_data,
  family = bernoulli()
)
```

### Lagged Predictors for Temporal Precedence

```r
# Create lagged predictors within person
model_data <- data |>
  mutate(
    # Lagged values (from previous timepoint)
    predictor_lag = lag(predictor, order_by = time),
    predictor_dev_lag = lag(predictor_dev, order_by = time),
    .by = participant_id
  )

# Test if t-1 predicts outcome at t (establishes temporal precedence)
model_lagged <- brm(
  outcome ~ predictor_dev_lag_z + predictor_mean_z + (1 | participant_id),
  ...
)
```

## Extracting and Interpreting Results

### Extract Posterior Samples

```r
posterior <- as_draws_df(model)

# Access specific parameter
samples <- posterior$b_predictor_z

# Summary statistics
tibble(
  estimate = median(samples),
  lower_95 = quantile(samples, 0.025),
  upper_95 = quantile(samples, 0.975),
  lower_80 = quantile(samples, 0.10),
  upper_80 = quantile(samples, 0.90),
  prob_negative = mean(samples < 0),
  prob_positive = mean(samples > 0)
)
```

### Odds Ratios (for logistic models)

```r
# Convert log-odds to odds ratios
effects_df <- effects_df |>
  mutate(
    OR = exp(estimate),
    OR_lower = exp(lower_95),
    OR_upper = exp(upper_95)
  )
```

### Posterior Probability of Direction

```r
# P(effect is protective)
prob_protective <- mean(posterior$b_predictor < 0)

# P(effect is harmful)
prob_harmful <- mean(posterior$b_predictor > 0)

# P(|effect| > some threshold)
prob_meaningful <- mean(abs(posterior$b_predictor) > 0.1)
```

### Compare Effect Magnitudes

```r
# Test if within-person effect is larger than between-person
diff <- abs(posterior$b_predictor_dev_z) - abs(posterior$b_predictor_mean_z)
prob_within_larger <- mean(diff > 0)

cat(sprintf("P(|within| > |between|) = %.1f%%\n", 100 * prob_within_larger))
```

## Marginal Effects with marginaleffects

For brms models marginaleffects also needs the `collapse` package installed.

### Average Marginal Effects (AME)

```r
# Change in P(outcome) per 1 unit change in predictor
ame <- avg_slopes(
  model,
  variables = c("predictor1_z", "predictor2_z"),
  type = "response"  # Probability scale
)

print(ame)
```

### Predictions at Specific Values

```r
# Predictions at low (-1 SD), mean (0), and high (+1 SD)
preds <- predictions(
  model,
  newdata = datagrid(
    model = model,
    predictor_z = c(-1, 0, 1)
  ),
  type = "response",
  re_formula = NA  # Population-level (ignore random effects)
)

as.data.frame(preds) |>
  select(predictor_z, estimate, conf.low, conf.high)
```

### Marginal Effect Plots

```r
# condition = draws a smooth curve over a grid; by = would average at every
# observed value, which is jagged for a continuous predictor
plot_predictions(
  model,
  condition = "predictor_z",
  type = "response",
  re_formula = NA
) +
  labs(
    title = "Effect of Predictor on Outcome",
    x = "Predictor (standardized)",
    y = "P(Outcome)"
  ) +
  scale_y_continuous(labels = scales::percent) +
  theme_minimal()
```

### Comparing Slopes Across Models

```r
# Extract AME from multiple models
ame_model1 <- avg_slopes(model1, variables = "predictor_z", type = "response")
ame_model2 <- avg_slopes(model2, variables = "predictor_z", type = "response")

comparison <- bind_rows(
  as.data.frame(ame_model1) |> mutate(model = "Full"),
  as.data.frame(ame_model2) |> mutate(model = "Simple")
)
```

## Model Diagnostics

### Check MCMC Convergence

```r
# Trace plots
mcmc_trace(model, pars = c("b_Intercept", "b_predictor_z"))

# R-hat (should be < 1.01)
summary(model)$fixed$Rhat

# Effective sample size (should be > 400)
summary(model)$fixed$Bulk_ESS
summary(model)$fixed$Tail_ESS
```

### Posterior Predictive Checks

```r
pp_check(model)
pp_check(model, type = "stat", stat = "mean")
pp_check(model, type = "stat_2d", stat = c("mean", "sd"))
```

### Prior-Posterior Comparison

```r
# Which priors were used
prior_summary(model)

# Requires sample_prior = "yes" in brm(). prior_draws() columns are named by
# class (e.g. "b", "Intercept", "sd_group"), not by coefficient
prior_vs_post <- bind_rows(
  tibble(value = prior_draws(model)$b, source = "prior"),
  tibble(value = as_draws_df(model)$b_predictor_z, source = "posterior")
)

ggplot(prior_vs_post, aes(x = value, fill = source)) +
  geom_density(alpha = 0.5) +
  labs(x = "b_predictor_z", y = NULL)
```

If the posterior looks like the prior, the data say little about that
parameter: report that, rather than the posterior as a finding.

## tidybayes for Posterior Manipulation

```r
# Extract draws in tidy format
draws <- model |>
  spread_draws(b_predictor1_z, b_predictor2_z) |>
  mutate(
    OR_predictor1 = exp(b_predictor1_z),
    OR_predictor2 = exp(b_predictor2_z)
  )

# Summarize
draws |>
  median_qi(OR_predictor1, OR_predictor2, .width = c(0.80, 0.95))

# Visualize
draws |>
  ggplot(aes(x = OR_predictor1)) +
  stat_halfeye() +
  geom_vline(xintercept = 1, linetype = "dashed") +
  labs(x = "Odds Ratio", y = NULL)
```

## Workflow Summary

1. **Define causal DAG** with dagitty
2. **Check DAG** against data with `localTests()` (look for contradictions)
3. **Identify adjustment sets** for target effects
4. **Specify priors** based on domain knowledge
5. **Prior predictive check** (`sample_prior = "only"`, then `pp_check()`)
6. **Fit brms model** with random effects for nested data, `backend = "stanli"`
7. **Check diagnostics** (convergence, PPCs)
8. **Extract posteriors** for inference
9. **Compute marginal effects** on interpretable scale
10. **Visualize** effects with uncertainty

## Anti-Patterns to Avoid

```r
# WRONG: Using contemporaneous predictors when temporal order matters
outcome_t ~ predictor_t  # Shows co-occurrence, not temporal precedence

# CORRECT: Use lagged predictors to establish temporal precedence
outcome_t ~ predictor_t_minus_1

# WRONG: Ignoring clustering
brm(outcome ~ predictor, data = longitudinal_data)

# CORRECT: Account for repeated measures
brm(outcome ~ predictor + (1 | participant_id), data = longitudinal_data)

# WRONG: Interpreting within-person effects from between-person variation
# Using person aggregates when you have time-varying data

# CORRECT: Person-mean centering to separate effects
outcome ~ predictor_mean_z + predictor_dev_z + (1 | id)
```
