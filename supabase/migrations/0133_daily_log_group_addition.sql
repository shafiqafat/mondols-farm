-- 0133_daily_log_group_addition.sql
-- Add born/purchased stock to an existing group-tracked entity through Daily Log.
-- Existing event history and latest-first reversal protection are retained.
BEGIN;

-- 0053_validate_event_eligibility.sql
-- Enforce species category and capability eligibility
-- inside record_entity_event().

create or replace function public.record_entity_event(
  p_entity_id uuid,
  p_event_type text,
  p_payload jsonb,
  p_occurred_at date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_entity public.farm_entities%rowtype;
  v_lifecycle public.entity_lifecycle%rowtype;

  v_species_category text;
  v_species_capabilities jsonb;

  v_current_quantity numeric;
  v_event_quantity numeric;
  v_new_quantity numeric;
  v_new_status text;
  v_event_id uuid;

begin
  ---------------------------------------------------------------------------
  -- Authentication
  ---------------------------------------------------------------------------

  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  if not public.farm_can_write() then
    raise exception 'Write permission required';
  end if;


  ---------------------------------------------------------------------------
  -- Basic input validation
  ---------------------------------------------------------------------------

  if p_entity_id is null then
    raise exception 'Entity is required.';
  end if;

  if nullif(trim(coalesce(p_event_type, '')), '') is null then
    raise exception 'Event type is required.';
  end if;

  if p_occurred_at is null then
    raise exception 'Event date is required.';
  end if;


  ---------------------------------------------------------------------------
  -- Only operational events belong to this RPC.
  ---------------------------------------------------------------------------

  if p_event_type not in (
    'weight_check',
    'feed_given',
    'egg_count',
    'harvest',
    'treatment',
    'mortality',
    'addition',
    'breeding',
    'purchase',
    'sale',
    'planting',
    'fertilizer_applied',
    'irrigation',
    'pest_observation',
    'growth_stage',
    'processing',
    'health_note',
    'other'
  ) then
    raise exception 'Unsupported event type "%".', p_event_type;
  end if;


  ---------------------------------------------------------------------------
  -- No future operational events.
  ---------------------------------------------------------------------------

  if p_occurred_at > current_date then
    raise exception 'Event date cannot be in the future.';
  end if;


  ---------------------------------------------------------------------------
  -- Lock the entity before reading lifecycle data.
  ---------------------------------------------------------------------------

  select *
    into v_entity
  from public.farm_entities
  where id = p_entity_id
  for update;

  if not found then
    raise exception 'Entity not found.';
  end if;


  ---------------------------------------------------------------------------
  -- Only active entities can receive operational events.
  ---------------------------------------------------------------------------

  if v_entity.status <> 'active' then
    raise exception
      'Entity with status "%" cannot receive operational events.',
      v_entity.status;
  end if;


  ---------------------------------------------------------------------------
  -- Load species category and capabilities.
  ---------------------------------------------------------------------------

  select
    sc.category,
    coalesce(sc.capabilities, '{}'::jsonb)
  into
    v_species_category,
    v_species_capabilities
  from public.species_config sc
  where sc.id = v_entity.species_config_id;

  if not found then
    raise exception 'Species configuration not found.';
  end if;


  ---------------------------------------------------------------------------
  -- Tracking-mode event rules
  ---------------------------------------------------------------------------

  if p_event_type in (
    'weight_check',
    'feed_given',
    'egg_count',
    'treatment',
    'mortality',
    'addition',
    'breeding',
    'purchase',
    'sale'
  )
  and v_entity.tracking_mode not in ('individual', 'group') then

    raise exception
      'Event type % is not allowed for tracking mode %',
      p_event_type,
      v_entity.tracking_mode;

  end if;


  if p_event_type = 'harvest'
  and v_entity.tracking_mode not in ('group', 'area') then

    raise exception
      'Harvest is not allowed for tracking mode %',
      v_entity.tracking_mode;

  end if;


  if p_event_type in (
    'planting',
    'fertilizer_applied',
    'irrigation',
    'pest_observation',
    'growth_stage'
  )
  and v_entity.tracking_mode <> 'area' then

    raise exception
      'Event type % is only allowed for area tracking',
      p_event_type;

  end if;


  if p_event_type = 'processing'
  and v_entity.tracking_mode not in ('group', 'area') then

    raise exception
      'Processing is not allowed for tracking mode %',
      v_entity.tracking_mode;

  end if;


  if p_event_type in ('health_note', 'other')
  and v_entity.tracking_mode not in ('individual', 'group', 'area') then

    raise exception
      'Event type % is not allowed for tracking mode %',
      p_event_type,
      v_entity.tracking_mode;

  end if;


  ---------------------------------------------------------------------------
  -- Species category event rules
  --
  -- Crop/fodder-specific operational events are only valid for
  -- crop and fodder species.
  ---------------------------------------------------------------------------

  if p_event_type in (
    'planting',
    'fertilizer_applied',
    'irrigation',
    'pest_observation',
    'growth_stage',
    'processing'
  )
  and v_species_category not in ('crop', 'fodder') then

    raise exception
      'Event type % is not allowed for species category %',
      p_event_type,
      v_species_category;

  end if;


  ---------------------------------------------------------------------------
  -- Species capability event rules
  ---------------------------------------------------------------------------

  if p_event_type = 'weight_check'
  and not (v_species_capabilities ? 'weight') then

    raise exception
      'Event type % requires the weight capability.',
      p_event_type;

  end if;


  if p_event_type = 'feed_given'
  and not (v_species_capabilities ? 'feed') then

    raise exception
      'Event type % requires the feed capability.',
      p_event_type;

  end if;


  if p_event_type = 'egg_count'
  and not (v_species_capabilities ? 'egg') then

    raise exception
      'Event type % requires the egg capability.',
      p_event_type;

  end if;


  if p_event_type = 'breeding'
  and not (v_species_capabilities ? 'breeding') then

    raise exception
      'Event type % requires the breeding capability.',
      p_event_type;

  end if;


  if p_event_type in ('treatment', 'health_note')
  and not (v_species_capabilities ? 'health') then

    raise exception
      'Event type % requires the health capability.',
      p_event_type;

  end if;


  if p_event_type = 'harvest'
  and not (v_species_capabilities ? 'harvest') then

    raise exception
      'Event type % requires the harvest capability.',
      p_event_type;

  end if;


  ---------------------------------------------------------------------------
  -- Addition is intentionally limited to group-tracked entities.
  ---------------------------------------------------------------------------

  if p_event_type = 'addition' and v_entity.tracking_mode <> 'group' then
    raise exception 'Addition events are only supported for group-tracked entities.';
  end if;


  ---------------------------------------------------------------------------
  -- Database-level validation for quantity-changing events.
  -- Individual entities use implicit quantity 1 for lifecycle events.
  ---------------------------------------------------------------------------

  if v_entity.tracking_mode = 'group' then

    -------------------------------------------------------------------------
    -- Group purchase
    -------------------------------------------------------------------------

    if p_event_type = 'addition' then

      if p_payload ? 'quantity' = false then
        raise exception 'Addition quantity is required.';
      end if;

      v_event_quantity := (p_payload->>'quantity')::numeric;

      if v_event_quantity is null
         or v_event_quantity < 1
         or v_event_quantity <> floor(v_event_quantity) then
        raise exception 'Addition quantity must be a whole number of at least 1.';
      end if;

      if coalesce(p_payload->>'source', '') not in ('born', 'purchased') then
        raise exception 'Addition source must be born or purchased.';
      end if;

    elsif p_event_type = 'purchase' then

      if p_payload ? 'quantity' = false then
        raise exception 'Purchase quantity is required.';
      end if;

      v_event_quantity := (p_payload->>'quantity')::numeric;

      if v_event_quantity is null or v_event_quantity <= 0 then
        raise exception 'Purchase quantity must be greater than 0.';
      end if;

    -------------------------------------------------------------------------
    -- Group sale
    -------------------------------------------------------------------------

    elsif p_event_type = 'sale' then

      if p_payload ? 'quantity' = false then
        raise exception 'Sale quantity is required.';
      end if;

      v_event_quantity := (p_payload->>'quantity')::numeric;

      if v_event_quantity is null or v_event_quantity <= 0 then
        raise exception 'Sale quantity must be greater than 0.';
      end if;


    -------------------------------------------------------------------------
    -- Group mortality
    -------------------------------------------------------------------------

    elsif p_event_type = 'mortality' then

      if p_payload ? 'quantity' = false then
        raise exception 'Mortality quantity is required.';
      end if;

      v_event_quantity := (p_payload->>'quantity')::numeric;

      if v_event_quantity is null
         or v_event_quantity < 1
         or v_event_quantity <> floor(v_event_quantity) then

        raise exception
          'Mortality quantity must be a whole number of at least 1.';

      end if;

    end if;


  ---------------------------------------------------------------------------
  -- Individual entities use implicit quantity 1.
  ---------------------------------------------------------------------------

  elsif v_entity.tracking_mode = 'individual' then

    if p_event_type in ('purchase', 'sale', 'mortality') then
      v_event_quantity := 1;
    end if;

  end if;


  ---------------------------------------------------------------------------
  -- Individual entities have lifecycle-aware date boundaries.
  ---------------------------------------------------------------------------

  if v_entity.tracking_mode = 'individual' then

    select *
      into v_lifecycle
    from public.entity_lifecycle
    where entity_id = p_entity_id;


    -------------------------------------------------------------------------
    -- Event cannot occur before birth.
    -------------------------------------------------------------------------

    if found and v_lifecycle.birth_date is not null then

      if p_occurred_at < v_lifecycle.birth_date then

        raise exception
          'Event date cannot be before the entity''s birth date.';

      end if;

    end if;


    -------------------------------------------------------------------------
    -- Event cannot occur before acquisition.
    -------------------------------------------------------------------------

    if v_entity.acquired_at is not null then

      if p_occurred_at < v_entity.acquired_at::date then

        raise exception
          'Event date cannot be before the entity''s acquisition date.';

      end if;

    end if;

  end if;


  ---------------------------------------------------------------------------
  -- Prepare quantity/status transition.
  ---------------------------------------------------------------------------

  v_current_quantity := coalesce(v_entity.quantity, 0);
  v_new_quantity := v_current_quantity;
  v_new_status := v_entity.status;


  ---------------------------------------------------------------------------
  -- GROUP quantity movement.
  ---------------------------------------------------------------------------

  if v_entity.tracking_mode = 'group' then

    -------------------------------------------------------------------------
    -- Purchase adds quantity.
    -------------------------------------------------------------------------

    if p_event_type in ('purchase', 'addition') then

      v_new_quantity := v_current_quantity + v_event_quantity;

    -------------------------------------------------------------------------
    -- Sale removes quantity.
    -------------------------------------------------------------------------

    elsif p_event_type = 'sale' then

      if v_event_quantity > v_current_quantity then

        raise exception
          'Sale quantity cannot exceed the current entity quantity.';

      end if;

      v_new_quantity := v_current_quantity - v_event_quantity;


    -------------------------------------------------------------------------
    -- Mortality removes quantity.
    -------------------------------------------------------------------------

    elsif p_event_type = 'mortality' then

      if v_event_quantity > v_current_quantity then

        raise exception
          'Mortality quantity cannot exceed the current entity quantity.';

      end if;

      v_new_quantity := v_current_quantity - v_event_quantity;

    end if;


  ---------------------------------------------------------------------------
  -- INDIVIDUAL terminal events.
  ---------------------------------------------------------------------------

  elsif v_entity.tracking_mode = 'individual' then

    -------------------------------------------------------------------------
    -- Sale marks individual entity as sold.
    -------------------------------------------------------------------------

    if p_event_type = 'sale' then

      v_new_quantity := 0;
      v_new_status := 'sold';


    -------------------------------------------------------------------------
    -- Mortality marks individual entity as deceased.
    -------------------------------------------------------------------------

    elsif p_event_type = 'mortality' then

      v_new_quantity := 0;
      v_new_status := 'deceased';

    end if;

  end if;


  ---------------------------------------------------------------------------
  -- Quantity safety.
  ---------------------------------------------------------------------------

  if v_new_quantity < 0 then
    raise exception 'Entity quantity cannot become negative.';
  end if;


  ---------------------------------------------------------------------------
  -- Record the operational event.
  ---------------------------------------------------------------------------

  insert into public.entity_events (
    entity_id,
    type,
    payload,
    occurred_at
  )
  values (
    p_entity_id,
    p_event_type,
    coalesce(p_payload, '{}'::jsonb),
    p_occurred_at
  )
  returning id into v_event_id;


  ---------------------------------------------------------------------------
  -- Quantity/status transition happens atomically.
  ---------------------------------------------------------------------------

  if v_new_quantity <> v_current_quantity
     or v_new_status <> v_entity.status then

    update public.farm_entities
    set
      quantity = v_new_quantity,
      status = v_new_status
    where id = p_entity_id;

  end if;


  ---------------------------------------------------------------------------
  -- Return result.
  ---------------------------------------------------------------------------

  return jsonb_build_object(
    'event_id', v_event_id,
    'entity_id', p_entity_id,
    'event_type', p_event_type,
    'previous_quantity', v_current_quantity,
    'new_quantity', v_new_quantity,
    'previous_status', v_entity.status,
    'new_status', v_new_status
  );

end;
$$;


-------------------------------------------------------------------------------
-- Permissions
-------------------------------------------------------------------------------

revoke all on function public.record_entity_event(
  uuid,
  text,
  jsonb,
  date
) from public;

grant execute on function public.record_entity_event(
  uuid,
  text,
  jsonb,
  date
) to authenticated;
/*
 * 0056_protect_event_reversal_order.sql
 *
 * Prevents reversal of an older quantity/lifecycle event
 * when a later unreversed event depends on it.
 */

create or replace function public.reverse_entity_event(
  p_event_id uuid,
  p_reversal_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_event public.entity_events%rowtype;
  v_entity public.farm_entities%rowtype;
  v_latest_event_id uuid;

  v_event_quantity numeric := 0;
  v_current_quantity numeric := 0;
  v_new_quantity numeric := 0;

  v_previous_status text;
  v_new_status text;

  v_reason text;
begin

  /*
   * Validate reversal reason.
   */
  v_reason := nullif(trim(p_reversal_reason), '');

  if v_reason is null then
    raise exception
      'A reversal reason is required.';
  end if;


  /*
   * Lock the event.
   */
  select *
    into v_event
  from public.entity_events
  where id = p_event_id
  for update;

  if not found then
    raise exception
      'Entity event not found.';
  end if;


  /*
   * Already reversed events cannot be reversed again.
   */
  if v_event.reversed_at is not null then
    raise exception
      'This entity event has already been reversed.';
  end if;


  /*
   * Only currently supported reversible events.
   */
  if v_event.type not in (
    'purchase',
    'sale',
    'mortality',
    'addition'
  ) then
    raise exception
      'This event type cannot be reversed.';
  end if;


  /*
   * Lock the entity.
   */
  select *
    into v_entity
  from public.farm_entities
  where id = v_event.entity_id
  for update;

  if not found then
    raise exception
      'Entity associated with this event was not found.';
  end if;


  /*
   * Find the latest unreversed quantity/lifecycle event.
   *
   * occurred_at is the primary chronological field.
   * created_at breaks ties.
   */
  select id
    into v_latest_event_id
  from public.entity_events
  where entity_id = v_event.entity_id
    and reversed_at is null
    and type in (
      'purchase',
      'sale',
      'mortality',
      'addition'
    )
  order by occurred_at desc, created_at desc, id desc
  limit 1;


  /*
   * Only the latest applicable event may currently
   * be reversed.
   */
  if v_latest_event_id is distinct from v_event.id then
    raise exception
      'This event cannot be reversed yet because a later unreversed quantity or lifecycle event exists.';
  end if;


  v_current_quantity := coalesce(v_entity.quantity, 0);
  v_new_quantity := v_current_quantity;

  v_previous_status := v_entity.status;
  v_new_status := v_entity.status;


  /*
   * INDIVIDUAL TRACKING
   */
  if v_entity.tracking_mode = 'individual' then

    if v_event.type = 'addition' then

      raise exception 'Addition events are only reversible for group-tracked entities.';

    elsif v_event.type = 'purchase' then

      v_new_quantity := v_current_quantity;
      v_new_status := v_entity.status;

    elsif v_event.type = 'sale' then

      v_new_quantity := 1;
      v_new_status := 'active';

    elsif v_event.type = 'mortality' then

      v_new_quantity := 1;
      v_new_status := 'active';

    end if;


  /*
   * GROUP TRACKING
   */
  elsif v_entity.tracking_mode = 'group' then

    v_event_quantity :=
      coalesce(
        (v_event.payload ->> 'quantity')::numeric,
        0
      );

    if v_event_quantity <= 0 then
      raise exception
        'Reversible group event has an invalid quantity.';
    end if;


    if v_event.type in ('purchase', 'addition') then

      if v_event_quantity > v_current_quantity then
        raise exception
          'Cannot reverse this purchase because the current entity quantity is too low.';
      end if;

      v_new_quantity :=
        v_current_quantity - v_event_quantity;


    elsif v_event.type in ('sale', 'mortality') then

      v_new_quantity :=
        v_current_quantity + v_event_quantity;

    end if;


  else

    raise exception
      'This entity tracking mode does not support event reversal.';

  end if;


  /*
   * Quantity safety.
   */
  if v_new_quantity < 0 then
    raise exception
      'Entity quantity cannot become negative.';
  end if;


  /*
   * Apply entity state reversal.
   */
  if v_new_quantity <> v_current_quantity
     or v_new_status <> v_entity.status then

    update public.farm_entities
    set
      quantity = v_new_quantity,
      status = v_new_status
    where id = v_entity.id;

  end if;


  /*
   * Preserve the historical event.
   */
  update public.entity_events
  set
    reversed_at = now(),
    reversed_by = auth.uid(),
    reversal_reason = v_reason
  where id = v_event.id;


  return jsonb_build_object(
    'event_id', v_event.id,
    'entity_id', v_entity.id,
    'event_type', v_event.type,
    'tracking_mode', v_entity.tracking_mode,
    'previous_quantity', v_current_quantity,
    'new_quantity', v_new_quantity,
    'previous_status', v_previous_status,
    'new_status', v_new_status,
    'reversed_at', now(),
    'reversal_reason', v_reason
  );

end;
$$;


revoke all on function public.reverse_entity_event(
  uuid,
  text
) from public;


grant execute on function public.reverse_entity_event(
  uuid,
  text
) to authenticated;

DO $migration$
DECLARE
  v_def text;
  v_old text;
  v_new text;
  v_count integer;
BEGIN
  -- process_daily_log: route Addition through the lifecycle RPC.
  v_def := pg_get_functiondef('public.process_daily_log(jsonb,jsonb,jsonb)'::regprocedure);
  v_old := $old$if v_event->>'type' = 'mortality' then$old$;
  v_new := $new$if v_event->>'type' in ('mortality', 'addition') then$new$;
  IF position(v_old in v_def) = 0 THEN RAISE EXCEPTION 'Could not patch process_daily_log event branch'; END IF;
  v_def := replace(v_def, v_old, v_new);
  v_old := $old$and ee.type = 'mortality';$old$;
  v_new := $new$and ee.type in ('mortality', 'addition');$new$;
  IF position(v_old in v_def) = 0 THEN RAISE EXCEPTION 'Could not patch process_daily_log lifecycle mapping'; END IF;
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;

  -- edit_daily_log: reapply Addition via record_entity_event and preserve its audit mapping.
  v_def := pg_get_functiondef('public.edit_daily_log(uuid,jsonb,jsonb,jsonb)'::regprocedure);
  v_old := $old$if v_event->>'type' = 'mortality' then$old$;
  v_new := $new$if v_event->>'type' in ('mortality', 'addition') then$new$;
  IF position(v_old in v_def) = 0 THEN RAISE EXCEPTION 'Could not patch edit_daily_log event branch'; END IF;
  v_def := replace(v_def, v_old, v_new);
  v_old := $old$           and v_old_type = 'mortality'$old$;
  v_new := $new$           and v_old_type = 'mortality'$new$;
  -- Keep the legacy-mortality compatibility clause unchanged; Addition always has an applied lifecycle event.
  EXECUTE v_def;
END;
$migration$;

COMMIT;
