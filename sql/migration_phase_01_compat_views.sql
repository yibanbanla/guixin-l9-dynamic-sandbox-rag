-- Phase 01: compatibility views for auditing legacy mappings.
-- Safe to run repeatedly.

create or replace view public.v_legacy_subskill_mapping_candidates as
select
    ss.id as legacy_sub_skill_id,
    ss.name as legacy_sub_skill_name,
    ss.vector_index as legacy_vector_index,
    atn.id as ability_id,
    atn.ability_code,
    atn.vector_index as atom_index
from public.sub_skills ss
left join public.ability_taxonomy_nodes atn
    on atn.layer = 1024
   and (
        atn.metadata->>'legacy_sub_skill_id' = ss.id::text
        or atn.ability_name = ss.name
   );
