-- Uploads counted by source and by day, forgotten the next (the worker's cron). It replaces `rate`, whose rows
-- were never deleted and whose hashes had a salt that is in this repository. `rate` is not read any more:
--   DROP TABLE rate;
CREATE TABLE IF NOT EXISTS rate_day (
  source TEXT NOT NULL,              -- SHA-256 of the sending network and RATE_SALT; `all` for everybody's
  day    INTEGER NOT NULL,           -- floor(epoch_ms / 86400000)
  count  INTEGER NOT NULL,
  PRIMARY KEY (source, day)
);
