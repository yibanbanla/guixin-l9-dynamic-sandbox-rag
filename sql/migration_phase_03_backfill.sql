-- Phase 03: legacy backfill starter.
-- Run in batches in production by adding assessment_id/candidate_id windows.
-- This maps old candidate_subskill_history into the new ledger only when a
-- taxonomy node already declares metadata.legacy_sub_skill_id.

insert into public.candidate_ability_contributions (
    candidate_id,
    assessment_id,
    ability_id,
    layer,
    score,
    weight,
    version,
    is_active
)
select
    csh.candidate_id,
    csh.assessment_id,
    atn.id as ability_id,
    1024 as layer,
    greatest(0, least(1, csh.score / 100.0))::numeric(6, 5) as score,
    coalesce(csh.relevance, 1.0)::numeric(8, 5) as weight,
    1 as version,
    true as is_active
from public.candidate_subskill_history csh
join public.ability_taxonomy_nodes atn
  on atn.layer = 1024
 and atn.metadata->>'legacy_sub_skill_id' = csh.sub_skill_id::text
on conflict (candidate_id, assessment_id, ability_id, version) do nothing;
