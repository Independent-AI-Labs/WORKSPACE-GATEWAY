-- Down: drop the learned scoring weights (refit recreates them).
DROP TABLE IF EXISTS llm_gateway.scoring_model_weights