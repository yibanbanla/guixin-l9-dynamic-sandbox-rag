-- Phase 02: dual-write helpers and snapshot refresh functions.
-- Safe to run repeatedly.

create or replace function public.upsert_candidate_ability_contribution(
    p_candidate_id uuid,
    p_assessment_id uuid,
    p_ability_id uuid,
    p_layer smallint,
    p_score numeric,
    p_weight numeric,
    p_version int
) returns void
language plpgsql
security definer
as $$
begin
    update public.candidate_ability_contributions
       set is_active = false
     where candidate_id = p_candidate_id
       and assessment_id = p_assessment_id
       and ability_id = p_ability_id
       and layer = p_layer
       and is_active = true;

    insert into public.candidate_ability_contributions (
        candidate_id,
        assessment_id,
        ability_id,
        layer,
        score,
        weight,
        version,
        is_active
    ) values (
        p_candidate_id,
        p_assessment_id,
        p_ability_id,
        p_layer,
        p_score,
        p_weight,
        p_version,
        true
    );
end;
$$;

create or replace function public.refresh_candidate_ability_snapshots(
    p_candidate_id uuid
) returns void
language plpgsql
security definer
as $$
begin
    delete from public.candidate_ability_snapshots
     where candidate_id = p_candidate_id;

    insert into public.candidate_ability_snapshots (
        candidate_id,
        ability_id,
        layer,
        score,
        confidence,
        aggregation_mode,
        assessment_count,
        last_assessment_id,
        updated_at
    )
    select
        candidate_id,
        ability_id,
        layer,
        case
            when sum(weight) = 0 then avg(score)
            else sum(score * weight) / sum(weight)
        end as score,
        least(1.0, count(*)::numeric / 5.0) as confidence,
        'weighted_active_contributions',
        count(distinct assessment_id),
        (array_agg(assessment_id order by created_at desc))[1],
        now()
    from public.candidate_ability_contributions
    where candidate_id = p_candidate_id
      and is_active = true
    group by candidate_id, ability_id, layer;
end;
$$;
