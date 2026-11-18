-- Year in review: one frozen snapshot per year, published on Dec 1.
--
-- The report for year Y covers [Dec 1 of Y-1, Dec 1 of Y) UTC, so it is complete
-- the moment it ships. It is computed once and stored as JSON rather than served
-- live: a published report must read the same next year even if a map is deleted
-- or a player is renamed in between.
--
--   * `published_at` doubles as the draft flag (NULL = draft, admin-only), same
--     convention as blog_post. Unpublishing drops the date.
--   * `payload` is the whole report; the page and /api/year/:year render from it
--     without touching the live tables.
--   * The admin PREVIEW is not stored: it is built on demand for the upcoming
--     window and never written, so previewing can't publish anything.

-- Up Migration
CREATE TABLE IF NOT EXISTS year_review (
  year         INTEGER PRIMARY KEY,
  window_start BIGINT NOT NULL,
  window_end   BIGINT NOT NULL,
  payload      JSONB  NOT NULL,
  generated_at BIGINT NOT NULL,
  published_at BIGINT
);

-- Down Migration
DROP TABLE IF EXISTS year_review;
