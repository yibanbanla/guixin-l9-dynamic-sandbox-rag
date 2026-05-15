-- Template seed for the locked 1024 atom ability library.
-- Replace generated placeholder names with the reviewed production taxonomy
-- before certification traffic is enabled.

insert into public.ability_library (
    atom_id,
    ability_code,
    ability_name,
    domain,
    status,
    metadata
)
select
    atom_id::smallint,
    'atom_' || lpad(atom_id::text, 4, '0') as ability_code,
    '待审核原子能力 ' || lpad(atom_id::text, 4, '0') as ability_name,
    'pending_review' as domain,
    'active' as status,
    jsonb_build_object('seed_source', 'template', 'requires_human_review', true) as metadata
from generate_series(1, 1024) as atom_id
on conflict (atom_id) do nothing;

select public.assert_ability_library_complete();
