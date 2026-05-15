-- Guixin L9 target schema for Supabase PostgreSQL 15+.
-- Requirements: pgcrypto and pgvector extensions.

create extension if not exists pgcrypto;
create extension if not exists vector;

create table if not exists public.ability_library (
    atom_id smallint primary key check (atom_id between 1 and 1024),
    ability_code text not null unique,
    ability_name text not null,
    domain text not null,
    status text not null default 'active' check (status in ('active', 'deprecated')),
    metadata jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

comment on table public.ability_library is
    'Locked 1024 atom ability library. A deploy migration must seed exactly atom_id 1..1024 before production cutover.';

create or replace function public.assert_ability_library_complete()
returns void
language plpgsql
as $$
declare
    atom_count int;
    missing_count int;
begin
    select count(*) into atom_count
    from public.ability_library
    where atom_id between 1 and 1024;

    select count(*) into missing_count
    from generate_series(1, 1024) expected(atom_id)
    left join public.ability_library actual
      on actual.atom_id = expected.atom_id
    where actual.atom_id is null;

    if atom_count <> 1024 or missing_count <> 0 then
        raise exception 'ability_library must contain exactly atom_id 1..1024; current_count=%, missing_count=%',
            atom_count,
            missing_count;
    end if;
end;
$$;

create or replace function public.smallint_array_between(
    values_to_check smallint[],
    min_value smallint,
    max_value smallint
) returns boolean
language sql
immutable
as $$
    select coalesce(bool_and(item between min_value and max_value), false)
    from unnest(values_to_check) as item
$$;

create table if not exists public.ability_taxonomy_nodes (
    id uuid primary key default gen_random_uuid(),
    ability_code text not null unique,
    ability_name text not null,
    layer smallint not null check (layer in (32, 128, 1024)),
    parent_id uuid null references public.ability_taxonomy_nodes(id) on delete restrict,
    vector_index int not null,
    atom_id smallint null references public.ability_library(atom_id) on delete restrict,
    status text not null default 'active' check (status in ('active', 'deprecated', 'draft')),
    metadata jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint chk_ability_vector_index_range check (
        (layer = 32 and vector_index between 1 and 32)
        or (layer = 128 and vector_index between 1 and 128)
        or (layer = 1024 and vector_index between 1 and 1024)
    ),
    constraint uq_ability_layer_vector_index unique (layer, vector_index),
    constraint uq_ability_id_layer unique (id, layer),
    constraint chk_ability_taxonomy_atom_binding check (
        (layer = 1024 and atom_id is not null and atom_id = vector_index)
        or (layer in (32, 128) and atom_id is null)
    )
);

create index if not exists idx_ability_taxonomy_nodes_layer
    on public.ability_taxonomy_nodes using btree (layer, status);

create index if not exists idx_ability_taxonomy_nodes_metadata_gin
    on public.ability_taxonomy_nodes using gin (metadata);

create table if not exists public.ability_taxonomy_edges (
    parent_id uuid not null references public.ability_taxonomy_nodes(id) on delete cascade,
    child_id uuid not null references public.ability_taxonomy_nodes(id) on delete cascade,
    weight numeric(6, 5) not null check (weight >= 0 and weight <= 1),
    rollup_mode text not null default 'weighted_mean'
        check (rollup_mode in ('weighted_mean', 'max', 'evidence_weighted')),
    created_at timestamptz not null default now(),
    primary key (parent_id, child_id),
    constraint chk_no_self_edge check (parent_id <> child_id)
);

create index if not exists idx_ability_taxonomy_edges_child
    on public.ability_taxonomy_edges using btree (child_id);

create table if not exists public.role_schemas (
    id uuid primary key default gen_random_uuid(),
    role_code text not null unique,
    role_name text not null,
    version text not null default 'v1',
    dimensions jsonb not null,
    allowed_atom_ids smallint[] not null,
    blueprint_ref text not null,
    status text not null default 'active' check (status in ('active', 'deprecated', 'draft')),
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),
    constraint chk_role_schema_atoms_not_empty check (array_length(allowed_atom_ids, 1) > 0),
    constraint chk_role_schema_atoms_range check (
        public.smallint_array_between(allowed_atom_ids, 1, 1024)
    )
);

create index if not exists idx_role_schemas_atoms_gin
    on public.role_schemas using gin (allowed_atom_ids);

create table if not exists public.role_schema_atoms (
    role_schema_id uuid not null references public.role_schemas(id) on delete cascade,
    atom_id smallint not null references public.ability_library(atom_id) on delete restrict,
    dimension_code text not null,
    weight numeric(6, 5) not null check (weight > 0 and weight <= 1),
    is_required boolean not null default false,
    created_at timestamptz not null default now(),
    primary key (role_schema_id, atom_id)
);

create index if not exists idx_role_schema_atoms_atom
    on public.role_schema_atoms using btree (atom_id);

create index if not exists idx_role_schema_atoms_dimension
    on public.role_schema_atoms using btree (role_schema_id, dimension_code);

create table if not exists public.assessment_question_instances (
    id uuid primary key default gen_random_uuid(),
    assessment_id uuid not null references public.assessments(id) on delete cascade,
    source_question_bank_id uuid null references public.question_bank(id) on delete set null,
    question_type text not null check (question_type in ('sandbox', 'prd', 'architecture', 'followup')),
    round_no int not null default 1 check (round_no > 0),
    difficulty_level numeric(4, 2) not null default 3.00 check (difficulty_level >= 1 and difficulty_level <= 5),
    generation_prompt_version text not null,
    question_payload jsonb not null,
    status text not null default 'active' check (status in ('active', 'cancelled', 'superseded')),
    created_at timestamptz not null default now()
);

create index if not exists idx_question_instances_assessment
    on public.assessment_question_instances using btree (assessment_id, round_no);

create index if not exists idx_question_instances_payload_gin
    on public.assessment_question_instances using gin (question_payload);

create table if not exists public.question_ability_bindings (
    question_instance_id uuid not null references public.assessment_question_instances(id) on delete cascade,
    ability_id uuid not null references public.ability_taxonomy_nodes(id) on delete restrict,
    layer smallint not null default 1024 check (layer = 1024),
    weight numeric(6, 5) not null check (weight > 0 and weight <= 1),
    binding_source text not null check (binding_source in ('llm_generated', 'rule_mapped', 'human_reviewed')),
    confidence numeric(6, 5) not null check (confidence >= 0 and confidence <= 1),
    created_at timestamptz not null default now(),
    primary key (question_instance_id, ability_id),
    constraint fk_question_binding_1024_node foreign key (ability_id, layer)
        references public.ability_taxonomy_nodes (id, layer)
        on delete restrict
);

create index if not exists idx_question_ability_bindings_ability
    on public.question_ability_bindings using btree (ability_id);

create table if not exists public.question_ability_scores (
    id uuid primary key default gen_random_uuid(),
    question_instance_id uuid not null references public.assessment_question_instances(id) on delete cascade,
    assessment_id uuid not null references public.assessments(id) on delete cascade,
    candidate_id uuid not null references public.candidates(id) on delete cascade,
    ability_id uuid not null references public.ability_taxonomy_nodes(id) on delete restrict,
    layer smallint not null default 1024 check (layer = 1024),
    raw_score numeric(5, 2) not null check (raw_score >= 0 and raw_score <= 100),
    normalized_score numeric(6, 5) not null check (normalized_score >= 0 and normalized_score <= 1),
    weight numeric(6, 5) not null check (weight > 0 and weight <= 1),
    contribution_score numeric(8, 5) not null check (contribution_score >= 0 and contribution_score <= 1),
    score_source text not null check (score_source in ('ai_grader', 'objective_rule', 'human_override')),
    grader_version text not null,
    evidence jsonb not null,
    created_at timestamptz not null default now(),
    constraint fk_question_score_1024_node foreign key (ability_id, layer)
        references public.ability_taxonomy_nodes (id, layer)
        on delete restrict
);

create index if not exists idx_question_ability_scores_assessment
    on public.question_ability_scores using btree (assessment_id, ability_id);

create index if not exists idx_question_ability_scores_candidate
    on public.question_ability_scores using btree (candidate_id, ability_id);

create index if not exists idx_question_ability_scores_evidence_gin
    on public.question_ability_scores using gin (evidence);

create table if not exists public.assessment_ability_aggregates (
    assessment_id uuid not null references public.assessments(id) on delete cascade,
    candidate_id uuid not null references public.candidates(id) on delete cascade,
    ability_id uuid not null references public.ability_taxonomy_nodes(id) on delete restrict,
    layer smallint not null check (layer in (32, 128, 1024)),
    aggregation_mode text not null default 'weighted_mean',
    score numeric(6, 5) not null check (score >= 0 and score <= 1),
    support_count int not null default 0 check (support_count >= 0),
    support_weight numeric(8, 5) not null default 0 check (support_weight >= 0),
    source_question_count int not null default 0 check (source_question_count >= 0),
    recomputed_at timestamptz not null default now(),
    primary key (assessment_id, ability_id),
    constraint fk_assessment_aggregate_layer_node foreign key (ability_id, layer)
        references public.ability_taxonomy_nodes (id, layer)
        on delete restrict
);

create index if not exists idx_assessment_ability_aggregates_candidate
    on public.assessment_ability_aggregates using btree (candidate_id, layer);

create table if not exists public.candidate_ability_contributions (
    candidate_id uuid not null references public.candidates(id) on delete cascade,
    assessment_id uuid not null references public.assessments(id) on delete cascade,
    ability_id uuid not null references public.ability_taxonomy_nodes(id) on delete restrict,
    layer smallint not null check (layer in (32, 128, 1024)),
    score numeric(6, 5) not null check (score >= 0 and score <= 1),
    weight numeric(8, 5) not null default 1 check (weight >= 0),
    version int not null default 1 check (version > 0),
    is_active boolean not null default true,
    created_at timestamptz not null default now(),
    primary key (candidate_id, assessment_id, ability_id, version),
    constraint fk_candidate_contribution_layer_node foreign key (ability_id, layer)
        references public.ability_taxonomy_nodes (id, layer)
        on delete restrict
);

create index if not exists idx_candidate_ability_contrib_active
    on public.candidate_ability_contributions using btree (candidate_id, ability_id, layer)
    where is_active = true;

create table if not exists public.candidate_ability_snapshots (
    candidate_id uuid not null references public.candidates(id) on delete cascade,
    ability_id uuid not null references public.ability_taxonomy_nodes(id) on delete restrict,
    layer smallint not null check (layer in (32, 128, 1024)),
    score numeric(6, 5) not null check (score >= 0 and score <= 1),
    confidence numeric(6, 5) not null default 0 check (confidence >= 0 and confidence <= 1),
    aggregation_mode text not null default 'mean_of_assessments',
    assessment_count int not null default 0 check (assessment_count >= 0),
    last_assessment_id uuid null references public.assessments(id) on delete set null,
    updated_at timestamptz not null default now(),
    primary key (candidate_id, ability_id),
    constraint fk_candidate_snapshot_layer_node foreign key (ability_id, layer)
        references public.ability_taxonomy_nodes (id, layer)
        on delete restrict
);

create index if not exists idx_candidate_ability_snapshots_layer_score
    on public.candidate_ability_snapshots using btree (layer, score desc);

create table if not exists public.candidate_vectors (
    candidate_id uuid primary key references public.candidates(id) on delete cascade,
    ability_vec_32 vector(32),
    ability_vec_128 vector(128),
    ability_vec_1024 vector(1024),
    profile_data jsonb not null default '{"verified_skills": [], "reranker_payload": ""}'::jsonb,
    vec_version text not null default 'ability-taxonomy-v1',
    last_certified_at timestamptz,
    updated_at timestamptz not null default now(),
    constraint chk_candidate_profile_verified_skills check (
        jsonb_typeof(profile_data->'verified_skills') = 'array'
    ),
    constraint chk_candidate_profile_reranker_payload check (
        jsonb_typeof(profile_data->'reranker_payload') = 'string'
    )
);

create index if not exists idx_candidate_vectors_profile_gin
    on public.candidate_vectors using gin (profile_data);

create index if not exists idx_candidate_vectors_vec32_hnsw
    on public.candidate_vectors using hnsw (ability_vec_32 vector_cosine_ops)
    with (m = 16, ef_construction = 64);

create index if not exists idx_candidate_vectors_vec128_hnsw
    on public.candidate_vectors using hnsw (ability_vec_128 vector_cosine_ops)
    with (m = 16, ef_construction = 64);

create index if not exists idx_candidate_vectors_vec1024_hnsw
    on public.candidate_vectors using hnsw (ability_vec_1024 vector_cosine_ops)
    with (m = 24, ef_construction = 96);

create table if not exists public.job_requirement_profiles (
    id uuid primary key default gen_random_uuid(),
    job_id uuid null references public.employer_jobs(id) on delete set null,
    query_text text not null,
    query_text_clean text not null,
    target_vec_32 vector(32),
    target_vec_128 vector(128),
    target_vec_1024 vector(1024),
    ability_weights jsonb not null default '{}'::jsonb,
    must_have_abilities jsonb not null default '[]'::jsonb,
    nice_to_have_abilities jsonb not null default '[]'::jsonb,
    llm_parse_payload jsonb not null default '{}'::jsonb,
    created_by uuid null references public.users(id) on delete set null,
    created_at timestamptz not null default now(),
    constraint chk_must_have_array check (jsonb_typeof(must_have_abilities) = 'array'),
    constraint chk_nice_to_have_array check (jsonb_typeof(nice_to_have_abilities) = 'array')
);

create index if not exists idx_job_requirement_profiles_created
    on public.job_requirement_profiles using btree (created_at desc);

create index if not exists idx_job_requirement_profiles_abilities_gin
    on public.job_requirement_profiles using gin (ability_weights);

create table if not exists public.search_sessions (
    id uuid primary key default gen_random_uuid(),
    requirement_profile_id uuid not null references public.job_requirement_profiles(id) on delete cascade,
    filters jsonb not null default '{}'::jsonb,
    mode text not null default 'hybrid_l1_l3' check (mode in ('hybrid_l1_l3', 'sparse_only', 'vector_only')),
    recall_plan jsonb not null default '{}'::jsonb,
    rerank_model text not null default 'mock-bge-reranker',
    created_by uuid null references public.users(id) on delete set null,
    created_at timestamptz not null default now()
);

create index if not exists idx_search_sessions_profile
    on public.search_sessions using btree (requirement_profile_id, created_at desc);

create table if not exists public.search_candidate_scores (
    search_session_id uuid not null references public.search_sessions(id) on delete cascade,
    candidate_id uuid not null references public.candidates(id) on delete cascade,
    score_32 numeric(6, 5),
    score_128 numeric(6, 5),
    score_1024 numeric(6, 5),
    score_sparse numeric(6, 5),
    score_filter numeric(6, 5),
    score_rerank numeric(6, 5),
    final_score numeric(6, 5),
    explanations jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),
    primary key (search_session_id, candidate_id)
);

create index if not exists idx_search_candidate_scores_final
    on public.search_candidate_scores using btree (search_session_id, final_score desc);
