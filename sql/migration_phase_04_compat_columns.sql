-- Phase 04: compatibility columns and indexes for compact fallback reads.
-- Preferred production read path is public.candidate_vectors.

alter table public.candidates
    add column if not exists profile_data jsonb not null default '{"verified_skills": [], "reranker_payload": ""}'::jsonb;

alter table public.candidates
    add column if not exists capability_vector vector(1024);

create index if not exists idx_candidates_profile_data_gin
    on public.candidates using gin (profile_data);

-- HNSW builds can be expensive. Run this in a separate maintenance window on
-- large datasets, after pgvector is installed and candidate rows are backfilled.
create index if not exists idx_candidates_capability_vector_hnsw
    on public.candidates using hnsw (capability_vector vector_cosine_ops)
    with (m = 24, ef_construction = 96);
