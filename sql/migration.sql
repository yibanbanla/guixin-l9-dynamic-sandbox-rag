-- Guixin L9 migration runner checklist.
-- Execute these files in order. They are intentionally split to avoid holding
-- one large transaction across views, functions, backfill, table alters, and
-- HNSW index builds.

-- 00. Target schema:
--     \i sql/ddl.sql

-- 01. Seed or load reviewed 1024 atom library:
--     \i sql/seed_ability_library_template.sql
--     select public.assert_ability_library_complete();

-- 02. Compatibility views:
--     \i sql/migration_phase_01_compat_views.sql

-- 03. Dual-write and snapshot functions:
--     \i sql/migration_phase_02_functions.sql

-- 04. Legacy score backfill:
--     \i sql/migration_phase_03_backfill.sql

-- 05. Compatibility columns and indexes:
--     \i sql/migration_phase_04_compat_columns.sql

-- Cutover checklist:
-- 1. New scoring writes question_ability_scores and candidate_ability_contributions.
-- 2. Run refresh_candidate_ability_snapshots(candidate_id) after every certified assessment.
-- 3. Application publishes candidate_vectors from snapshots.
-- 4. Search writes job_requirement_profiles and search_sessions before recall.
-- 5. Compare old search vs new search in gray release.
-- 6. After stability, mark candidates.skill_vector as compatibility-only.
