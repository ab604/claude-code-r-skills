---
name: r-machine-learning
description: Patterns for machine learning in R with gradient boosting, regularized regression, ensembles, and leakage-safe cross-validation for grouped and longitudinal data. Use when building ML models in R.
---

# Machine Learning in R

*Gradient boosting, regularized regression, stacking, and leakage-safe CV*

The examples use a binary outcome and longitudinal data (repeated rows per
subject). Column names are placeholders: `subject_id`, `time`, `outcome`,
`score`.

## Core Packages

```r
# Gradient boosting
library(xgboost)   # >= 3.0 (API changed: see notes below)
library(lightgbm)
library(catboost)  # not on CRAN: install from GitHub releases

# Regularized regression
library(glmnet)    # Elastic Net, Ridge, Lasso

# Random forests / Extra Trees
library(ranger)

# Utilities
library(pROC)      # AUC
library(caret)     # dummyVars() fails unless caret is attached
library(slider)    # leakage-safe rolling features
library(tidyverse)
```

## The Leakage Rules

Most optimistic CV results come from one of these. Check every pipeline
against them.

1. **Split by subject, not by row.** Rows from one subject in both train and
   test folds let the model memorise the subject.
2. **Fit every learned step inside the training fold**: encoders, scalers,
   imputers, feature selection, and hyperparameter tuning.
3. **Never early-stop on the test fold.** Early stopping selects the number of
   rounds; selecting on the test fold leaks it. Use an inner validation split.
4. **Features at time t use only information available at time t.** A
   person-mean or trend over the whole series includes the future.
5. **The meta-learner trains on out-of-fold predictions only**, and its own
   performance needs its own out-of-sample estimate.

## Cross-Validation

### Stratified Grouped K-Fold

Assign whole subjects to folds, stratified by each subject's outcome rate so
folds have similar class balance.

```r
make_group_folds <- function(data, id_col, outcome_col, k = 5,
                             n_strata = 4, seed = 1) {
  subjects <- data |>
    summarise(rate = mean(.data[[outcome_col]]), .by = all_of(id_col)) |>
    mutate(stratum = ntile(rate, n_strata))

  subjects <- withr::with_seed(seed, {
    subjects |>
      mutate(fold = sample(rep_len(seq_len(k), n())), .by = stratum)
  })

  data |>
    left_join(select(subjects, all_of(id_col), fold),
              by = id_col, relationship = "many-to-one") |>
    pull(fold)
}

fold_ids <- make_group_folds(data, "subject_id", "outcome", k = 5)
```

`rsample::group_vfold_cv(data, group = subject_id, strata = ...)` is the
tidymodels equivalent if you are already in that ecosystem. Its `strata` must be
constant within each subject, so compute a subject-level stratum first.

### Inner Validation Split for Early Stopping

```r
# Hold out a share of the TRAINING fold's subjects for early stopping
split_inner <- function(train_data, id_col, prop = 0.2, seed = 1) {
  ids <- unique(train_data[[id_col]])
  valid_ids <- withr::with_seed(seed, sample(ids, ceiling(prop * length(ids))))
  is_valid <- train_data[[id_col]] %in% valid_ids
  list(fit = train_data[!is_valid, ], valid = train_data[is_valid, ])
}
```

### Feature Preparation (Fit on Train, Apply to Test)

```r
prepare_features <- function(data, outcome_col, exclude_cols, dummy_model = NULL) {
  features <- data |>
    select(-all_of(c(exclude_cols, outcome_col))) |>
    mutate(across(where(is.character), as.factor))

  if (is.null(dummy_model) && any(map_lgl(features, is.factor))) {
    dummy_model <- caret::dummyVars(~ ., data = features)
  }
  if (!is.null(dummy_model)) {
    features <- predict(dummy_model, newdata = features) |> as_tibble()
  }

  x <- features |> mutate(across(everything(), as.numeric)) |> as.matrix()

  list(matrix = x, labels = data[[outcome_col]],
       feature_names = colnames(x), dummy_model = dummy_model)
}
```

### CV Loop

```r
exclude <- c("subject_id", "time")

oof <- map(seq_len(k), \(i) {
  train <- data[fold_ids != i, ]
  test  <- data[fold_ids == i, ]
  inner <- split_inner(train, "subject_id")

  fit_prep   <- prepare_features(inner$fit, "outcome", exclude)
  valid_prep <- prepare_features(inner$valid, "outcome", exclude, fit_prep$dummy_model)
  test_prep  <- prepare_features(test, "outcome", exclude, fit_prep$dummy_model)

  model <- train_xgb(fit_prep, valid_prep)  # early-stops on valid, never test

  tibble(
    fold       = i,
    subject_id = test$subject_id,
    actual     = test_prep$labels,
    xgb        = predict(model, test_prep$matrix)
  )
}) |>
  list_rbind()
```

## Gradient Boosting Models

### XGBoost (>= 3.0)

xgboost 3.x renamed `watchlist` to `evals` and changed several defaults; see
the [migration guide](https://xgboost.readthedocs.io/en/latest/R-package/migration_guide.html).

```r
train_xgb <- function(fit_prep, valid_prep, params = xgb_params) {
  dfit   <- xgb.DMatrix(fit_prep$matrix,   label = fit_prep$labels)
  dvalid <- xgb.DMatrix(valid_prep$matrix, label = valid_prep$labels)

  xgb.train(
    params                = params,
    data                  = dfit,
    nrounds               = 1000,
    evals                 = list(valid = dvalid),  # inner split, not test
    early_stopping_rounds = 20,
    verbose               = 0
  )
}

xgb_params <- list(
  objective        = "binary:logistic",
  eval_metric      = "auc",
  max_depth        = 4,
  learning_rate    = 0.05,
  subsample        = 0.8,
  colsample_bytree = 0.8,
  min_child_weight = 5        # higher values resist overfitting rare events
)

importance <- xgb.importance(model = model)
```

### LightGBM

```r
lgb_params <- list(
  objective        = "binary",
  metric           = "auc",
  learning_rate    = 0.05,
  max_depth        = 4,
  num_leaves       = 15,      # <= 2^max_depth - 1
  bagging_fraction = 0.8,
  bagging_freq     = 1,       # bagging_fraction has no effect without this
  feature_fraction = 0.8,
  verbose          = -1
)

lgb_fit   <- lgb.Dataset(fit_prep$matrix, label = fit_prep$labels)
lgb_valid <- lgb.Dataset.create.valid(lgb_fit, valid_prep$matrix,
                                      label = valid_prep$labels)

lgb_model <- lgb.train(
  params                = lgb_params,
  data                  = lgb_fit,
  nrounds               = 1000,
  valids                = list(valid = lgb_valid),
  early_stopping_rounds = 20,
  verbose               = -1
)

lgb_preds <- predict(lgb_model, test_prep$matrix)
```

### CatBoost

Handles categorical features natively (pass a data frame with factors
instead of a dummy-encoded matrix to use this).

```r
cb_params <- list(
  loss_function  = "Logloss",
  eval_metric    = "AUC",
  learning_rate  = 0.05,
  depth          = 4,
  l2_leaf_reg    = 3,
  iterations     = 1000,
  od_type        = "Iter",    # overfitting detector = early stopping
  od_wait        = 20,
  use_best_model = TRUE,
  random_seed    = 1,
  verbose        = 0
)

cb_fit   <- catboost.load_pool(fit_prep$matrix,   label = fit_prep$labels)
cb_valid <- catboost.load_pool(valid_prep$matrix, label = valid_prep$labels)
cb_test  <- catboost.load_pool(test_prep$matrix)

cb_model <- catboost.train(cb_fit, test_pool = cb_valid, params = cb_params)
cb_preds <- catboost.predict(cb_model, cb_test, prediction_type = "Probability")
```

## Regularized Regression

### Elastic Net

`cv.glmnet()` splits rows at random by default. With repeated measures, pass
grouped `foldid`s so lambda is not tuned on leaked subjects.

```r
inner_folds <- make_group_folds(train, "subject_id", "outcome", k = 5)

en_cv <- cv.glmnet(
  x            = train_prep$matrix,
  y            = train_prep$labels,
  family       = "binomial",
  alpha        = 0.9,           # 90% L1 / 10% L2
  type.measure = "auc",
  foldid       = inner_folds    # grouped, not random rows
)

en_preds <- predict(en_cv, test_prep$matrix, s = "lambda.min",
                    type = "response") |> as.numeric()
```

glmnet standardizes features internally (`standardize = TRUE`), and
coefficients are returned on the original scale.

| Alpha | Penalty         | Use when                                 |
|-------|-----------------|------------------------------------------|
| 0     | Ridge (L2)      | Correlated features, stacking meta-learner |
| 0.5–0.9 | Elastic Net   | Many features, want some selection       |
| 1     | Lasso (L1)      | Strict sparsity                          |

## Extra Trees (ranger)

Split thresholds are drawn at random rather than optimised, which makes the
trees more different from each other and from boosting: useful for ensemble
diversity.

```r
et_model <- ranger(
  outcome ~ .,
  data          = mutate(train_df, outcome = factor(outcome)),  # factor for probabilities
  num.trees     = 500,
  splitrule     = "extratrees",
  min.node.size = 5,
  probability   = TRUE,
  seed          = 1
)

et_preds <- predict(et_model, test_df)$predictions[, "1"]
```

## Ensembles

### Stacking with a Ridge Meta-Learner

Train on OOF predictions. Constrain weights to be non-negative
(`lower.limits = 0`), which is standard stacking practice (Breiman, 1996) and
prevents the meta-learner from exploiting noise through negative weights.

```r
X_meta <- oof |> select(xgb, lgb, elasticnet, extratrees) |> as.matrix()

stack_cv <- cv.glmnet(
  x            = X_meta,
  y            = oof$actual,
  family       = "binomial",
  alpha        = 0,
  lower.limits = 0,
  type.measure = "auc",
  foldid       = oof$fold,  # reuse the outer group folds
  keep         = TRUE       # keep pre-validated predictions
)

coef(stack_cv, s = "lambda.min")  # a weight of 0 means that model adds nothing

# Out-of-sample estimate for the stack itself (still mildly optimistic:
# lambda was chosen on these same folds; use nested CV for a clean number)
stack_oof <- stack_cv$fit.preval[, stack_cv$index["min", 1]]
pROC::auc(oof$actual, stack_oof, levels = c(0, 1), direction = "<", quiet = TRUE)
```

Ways to get the stack's performance wrong:

- Comparing the stack's **in-sample** AUC with the base models' OOF AUC
- Training the meta-learner on in-sample (train-set) base predictions
- Tuning weights on OOF predictions, then reporting AUC on those same OOF
  predictions. Hill-climbing weight search has the same problem.

### Simple Averaging

```r
oof <- oof |> mutate(avg = (xgb + lgb + elasticnet + extratrees) / 4)
```

Always report this baseline. With few models and modest data it is often
within noise of the learned stack.

### Ensemble Diversity

Correlate OOF predictions between models. Base models that are highly
correlated add little; a linear model alongside tree models usually adds the
most diversity.

```r
oof |> select(xgb, lgb, elasticnet, extratrees) |> cor(method = "spearman")
```

## Feature Engineering for Longitudinal Data

Every feature for the row at time t must be computable from data up to t.
Sort first: slider and `lag()` work in row order.

```r
features <- data |>
  arrange(subject_id, time) |>
  mutate(
    # Lags and changes
    score_lag1   = lag(score, 1),
    score_lag2   = lag(score, 2),
    score_change = score - lag(score, 1),
    score_accel  = score_change - lag(score_change, 1),

    # Expanding (past-only) person mean and SD: NOT mean() over all rows
    score_mean_to_date = slide_dbl(score, \(x) mean(x, na.rm = TRUE), .before = Inf),
    score_sd_to_date   = slide_dbl(score, \(x) sd(x, na.rm = TRUE), .before = Inf),
    score_dev          = score - score_mean_to_date,

    # Rolling window (last 3 observations)
    score_roll_mean = slide_dbl(score, \(x) mean(x, na.rm = TRUE), .before = 2),
    score_roll_sd   = slide_dbl(score, \(x) sd(x, na.rm = TRUE), .before = 2),
    score_roll_max  = slide_dbl(score, \(x) max(x, na.rm = TRUE), .before = 2),

    # Trend to date (slope over past observations)
    score_slope_to_date = slide2_dbl(time, score, \(t, y) {
      if (sum(!is.na(y)) < 2) return(NA_real_)
      unname(coef(lm(y ~ t))[2])
    }, .before = Inf),

    .by = subject_id
  )
```

These features assume the outcome is measured *after* the row's
predictors (for example, outcome at t + 1). If the outcome is at t and
`score` at t is not available before it, lag every feature by one more step.

`mean(score)` with `.by = subject_id` is fine for **inference** models
(see the r-bayes skill's within-person centering) but leaks the future in a
**prediction** model.

## Evaluation

### Metrics

Always give `pROC::auc()` `levels` and `direction`. By default it picks whichever
direction gives the higher AUC, so a model that ranks cases backwards looks good
and small folds are biased upwards: random predictions on 60 rows averaged 0.56,
not 0.50.

```r
calculate_metrics <- function(actual, predicted_prob, threshold = 0.5) {
  eps   <- 1e-15
  p     <- pmin(pmax(predicted_prob, eps), 1 - eps)
  pred  <- as.integer(predicted_prob > threshold)
  tp <- sum(pred == 1 & actual == 1); fp <- sum(pred == 1 & actual == 0)
  fn <- sum(pred == 0 & actual == 1); tn <- sum(pred == 0 & actual == 0)

  tibble(
    auc       = as.numeric(pROC::auc(actual, predicted_prob, levels = c(0, 1),
                                     direction = "<", quiet = TRUE)),
    brier     = mean((predicted_prob - actual)^2),
    logloss   = -mean(actual * log(p) + (1 - actual) * log(1 - p)),
    precision = tp / (tp + fp),
    recall    = tp / (tp + fn),
    f1        = 2 * tp / (2 * tp + fp + fn),
    accuracy  = (tp + tn) / length(actual)
  )
}
```

With imbalanced outcomes, threshold 0.5 is rarely meaningful. Report AUC and
Brier score, and choose a threshold for the application's cost of false
positives versus false negatives.

### Pooled vs Per-Fold AUC

Both are used and neither is "the" right answer:

- **Pooled** (AUC over all OOF predictions together) uses every
  prediction, but mixes scores from models calibrated differently across folds,
  which can bias it downward.
- **Per-fold mean ± SD** respects that each fold is a different model, and its
  spread shows how stable the estimate is. It is noisy with small folds.

Report both, with the per-fold spread as the uncertainty:

```r
per_fold <- oof |>
  summarise(
    auc = as.numeric(pROC::auc(actual, xgb, levels = c(0, 1), direction = "<",
                               quiet = TRUE)),
    .by = fold
  )

tibble(
  pooled_auc = as.numeric(pROC::auc(oof$actual, oof$xgb, levels = c(0, 1),
                                    direction = "<", quiet = TRUE)),
  fold_mean  = mean(per_fold$auc),
  fold_sd    = sd(per_fold$auc)
)
```

Differences between models smaller than the fold-to-fold SD are not
evidence that one model is better.

### Feature Importance Across Folds

```r
aggregate_importance <- function(fold_importances) {
  fold_importances |>
    list_rbind(names_to = "fold") |>
    summarise(
      mean_gain = mean(Gain),
      sd_gain   = sd(Gain),
      n_folds   = n(),
      .by = Feature
    ) |>
    arrange(desc(mean_gain))
}
```

Gain importance describes the model, not causal effects, and is unstable
across correlated features.

## Hyperparameter Tuning

Tuning is a learned step: select hyperparameters inside each training fold
(nested CV), or the outer CV estimate is optimistic.

```r
param_grid <- tidyr::expand_grid(
  max_depth = c(3, 4, 6),
  learning_rate = c(0.03, 0.1),
  min_child_weight = c(1, 5)
)

# Inside each OUTER training fold: evaluate each row of param_grid with
# inner grouped CV, keep the best, refit, then score once on the outer test fold.
```

## Class Imbalance

```r
scale_pos_weight <- sum(labels == 0) / sum(labels == 1)
```

- XGBoost: `scale_pos_weight`; LightGBM: `scale_pos_weight` or
  `is_unbalance = TRUE`; ranger: `class.weights`
- Reweighting improves ranking for the minority class but **distorts predicted
  probabilities**. If probabilities matter (risk scores, decision thresholds),
  recalibrate (Platt or isotonic, fitted on held-out data) or skip reweighting
  and choose a threshold instead.
- glmnet `family = "binomial"` does not rebalance anything; pass `weights` if
  you want that.

## Algorithm Selection

| Algorithm   | Categorical features | Missing values  | Best use case                  |
|-------------|----------------------|-----------------|--------------------------------|
| XGBoost     | Encode or native     | Native          | General-purpose, stable        |
| LightGBM    | Encode or native     | Native          | Large data, speed              |
| CatBoost    | Native               | Native          | High-cardinality categoricals  |
| Elastic Net | Encode               | Impute first    | Many features, interpretability |
| Extra Trees | Encode               | Impute first    | Ensemble diversity             |

### Notes From One Project (Treat as Weak Priors)

On a longitudinal survey dataset (~350 engineered features, rare binary
outcome), these underperformed gradient boosting. This is one dataset, not a
general result: test them if your data differ.

- **TabNet**: OOF AUC ~0.69 vs ~0.81 for boosting; sensitive to encoding,
  costly to tune
- **KNN**: near chance (~0.57) with many features, even after normalization

## Saving Models

```r
# xgboost >= 3: saveRDS works; xgb.save() is portable across versions
xgb.save(xgb_model, "models/xgb.ubj")

# lightgbm: native text format is portable
lgb.save(lgb_model, "models/lgb.txt")

# catboost: models are external pointers, so saveRDS() does NOT keep them
catboost.save_model(cb_model, "models/catboost.cbm")

# glmnet / ranger / metadata: plain R objects
qs2::qs_save(
  list(stack = stack_cv, extratrees = et_model, oof = oof,
       config = list(folds = k, seed = 1, params = xgb_params)),
  "models/ensemble.qs2"
)
```

## Anti-Patterns to Avoid

```r
# WRONG: row-level folds with repeated measures (subject leakage)
folds <- caret::createFolds(data$outcome, k = 5)
# CORRECT: subject-level folds
fold_ids <- make_group_folds(data, "subject_id", "outcome", k = 5)

# WRONG: early stopping on the test fold
xgb.train(..., evals = list(test = dtest), early_stopping_rounds = 20)
# CORRECT: early stopping on an inner split of the training fold
xgb.train(..., evals = list(valid = dvalid), early_stopping_rounds = 20)

# WRONG: encoding fitted separately on test data (mismatched columns)
test_prep <- prepare_features(test, "outcome", exclude)
# CORRECT: reuse the training encoder
test_prep <- prepare_features(test, "outcome", exclude, fit_prep$dummy_model)

# WRONG: whole-series person summaries as prediction features
mutate(person_mean = mean(score), .by = subject_id)
# CORRECT: past-only expanding summaries
mutate(person_mean = slide_dbl(score, mean, .before = Inf), .by = subject_id)

# WRONG: random-row inner CV for glmnet on grouped data
cv.glmnet(x, y, nfolds = 5)
# CORRECT: grouped inner folds
cv.glmnet(x, y, foldid = inner_folds)

# WRONG: picking the best of many models/weights on OOF AUC and reporting
# that same AUC as the expected performance
# CORRECT: nested CV, or a held-out test set touched once
```
