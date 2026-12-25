-- BEHAVIOURAL assertions for 00263_typical_quantities, run as real roles.
--   scripts/db/dry-run-migration.sh apps/edge-functions/supabase/migrations/00263_typical_quantities.sql scripts/db/assert-typical-quantities.sql
-- Fixtures are minted inside the transaction and rolled back.
CREATE TEMP TABLE _r (k text, v boolean) ON COMMIT DROP;
GRANT ALL ON _r TO authenticated, anon, service_role;

-- Runs a statement that must be refused with one of the given SQLSTATEs; an allowed one is rolled back.
CREATE FUNCTION pg_temp.refused(p_name text, p_sql text, p_states text[]) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_state text := 'allowed';
BEGIN
  BEGIN
    EXECUTE p_sql;
    RAISE EXCEPTION 'allowed' USING ERRCODE = 'P0001';
  EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE;
  END;
  INSERT INTO _r VALUES (p_name || '_REFUSED', v_state = ANY (p_states));
END $$;

DO $$
DECLARE
  v_org uuid := gen_random_uuid(); v_org2 uuid := gen_random_uuid();
  v_owner uuid := gen_random_uuid(); v_pm uuid := gen_random_uuid(); v_con uuid := gen_random_uuid(); v_admin2 uuid := gen_random_uuid();
  v_m uuid := gen_random_uuid(); v_no uuid := gen_random_uuid(); v_foreign uuid := gen_random_uuid();
  v_set jsonb := jsonb_build_object('series', 'line_shop', 'variant', 'with_trunking', 'area_from_m2', 0, 'area_to_m2', 40, 'drawing', 'probe.pdf',
                                    'drawing_sha256', repeat('a', 64), 'result_sha256', repeat('b', 64));
  v_res jsonb; v_n int; v_q numeric; v_id uuid; u uuid;
BEGIN
  INSERT INTO public.organisations (id, name) VALUES (v_org, 'typical-quantities-probe'), (v_org2, 'typical-quantities-probe-2');
  FOREACH u IN ARRAY ARRAY[v_owner, v_pm, v_con, v_admin2] LOOP
    INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data)
    VALUES (u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'typical-quantities-probe-' || u || '@example.invalid', '', now(), now(), now(), '{}', '{}');
  END LOOP;
  INSERT INTO public.user_organisations (user_id, organisation_id, role, is_active) VALUES
    (v_owner, v_org, 'owner', true), (v_pm, v_org, 'project_manager', true), (v_con, v_org, 'contractor', true), (v_admin2, v_org2, 'admin', true);
  INSERT INTO public.rate_items (id, organisation_id, code, signature, category, description, unit) VALUES
    (v_m, v_org, 'PROBE-M', 'probe|m', 'probe', 'Probe length', 'm'), (v_no, v_org, 'PROBE-NO', 'probe|no', 'probe', 'Probe count', 'no'),
    (v_foreign, v_org2, 'PROBE-M', 'probe|m', 'probe', 'Probe length', 'm');

  -- ── Project manager: proposes, cannot confirm ──
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_pm::text, 'role', 'authenticated')::text, true);
  SET LOCAL ROLE authenticated;
  INSERT INTO public.material_spellings (organisation_id, spelling, basis) VALUES (v_org, 'Box EXT', 'what is EXT?');
  INSERT INTO _r VALUES ('pm_proposes_open_spelling', true);
  PERFORM pg_temp.refused('pm_confirms_spelling', format('UPDATE public.material_spellings SET status=''confirmed'', rate_item_id=%L WHERE organisation_id=%L', v_no, v_org), ARRAY['42501']);
  RESET ROLE;

  -- ── Owner ──
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  SET LOCAL ROLE authenticated;
  INSERT INTO public.material_spellings (organisation_id, spelling, rate_item_id, status, basis, confirmed_by) VALUES
    (v_org, 'Pipe  25', v_m, 'confirmed', 'schedule', v_con), (v_org, 'Pipe 25 drop', v_m, 'confirmed', 'schedule', NULL), (v_org, 'Socket', v_no, 'confirmed', 'schedule', NULL);
  SELECT count(*) INTO v_n FROM public.material_spellings WHERE status = 'confirmed' AND confirmed_by = v_owner;
  INSERT INTO _r VALUES ('confirmed_by_bound_to_caller', v_n = 3);
  PERFORM pg_temp.refused('one_spelling_two_materials', format('INSERT INTO public.material_spellings (organisation_id, spelling, basis) VALUES (%L, '' pipe 25 '', ''x'')', v_org), ARRAY['23505']);
  PERFORM pg_temp.refused('confirmed_without_material', format('INSERT INTO public.material_spellings (organisation_id, spelling, status, basis) VALUES (%L, ''zz'', ''confirmed'', ''x'')', v_org), ARRAY['23514']);
  PERFORM pg_temp.refused('spelling_to_other_org_item', format('INSERT INTO public.material_spellings (organisation_id, spelling, rate_item_id, status, basis) VALUES (%L, ''zz'', %L, ''confirmed'', ''x'')', v_org, v_foreign), ARRAY['23503']);
  PERFORM pg_temp.refused('delete_spelling', 'DELETE FROM public.material_spellings', ARRAY['42501']);

  v_res := public.typical_quantities_ingest(v_org, v_set, '[{"spelling":"PIPE 25","unit":"m","reading":10,"status":"booked"},{"spelling":"Pipe 25 drop","unit":"m","reading":2.5,"status":"booked"},{"spelling":"Socket","unit":"no","reading":4,"status":"hold","reason":"count differs"}]');
  INSERT INTO _r VALUES ('ingest_writes_set_and_lines', (v_res->>'lines')::int = 3 AND NOT (v_res->>'already')::boolean);
  SELECT usable_quantity INTO v_q FROM public.typical_quantities WHERE code = 'PROBE-M';
  INSERT INTO _r VALUES ('two_spellings_sum_to_one_material', v_q = 12.5);
  SELECT count(*) INTO v_n FROM public.typical_quantities WHERE code = 'PROBE-NO' AND reading = 4 AND usable_quantity IS NULL AND hold_reason = 'count differs';
  INSERT INTO _r VALUES ('held_line_shows_reading_not_usable', v_n = 1);
  v_res := public.typical_quantities_ingest(v_org, v_set, '[{"spelling":"PIPE 25","unit":"m","reading":10,"status":"booked"}]');
  INSERT INTO _r VALUES ('same_result_again_writes_nothing', (v_res->>'already')::boolean);

  -- A later run replaces the earlier one in the views; the earlier one stays on record.
  v_res := public.typical_quantities_ingest(v_org, v_set || jsonb_build_object('result_sha256', repeat('c', 64)), '[{"spelling":"Pipe 25","unit":"m","reading":11,"status":"booked"}]');
  SELECT usable_quantity INTO v_q FROM public.typical_quantities WHERE code = 'PROBE-M';
  SELECT count(*) INTO v_n FROM public.typical_quantity_sets;
  INSERT INTO _r VALUES ('latest_run_is_current_earlier_kept', v_q = 11 AND v_n = 2);

  v_res := public.typical_quantities_ingest(v_org, v_set || jsonb_build_object('result_sha256', repeat('d', 64)), '[{"spelling":"Pipe 25","unit":"m","reading":11,"status":"booked"},{"spelling":"Never seen","unit":"no","reading":1,"status":"booked"}]');
  SELECT count(*) INTO v_n FROM public.typical_quantities WHERE usable_quantity IS NOT NULL;
  INSERT INTO _r VALUES ('unknown_spelling_holds_whole_size', v_n = 0);
  v_res := public.typical_quantities_ingest(v_org, v_set || jsonb_build_object('result_sha256', repeat('e', 64)), '[{"spelling":"Pipe 25","unit":"no","reading":11,"status":"booked"}]');
  SELECT count(*) INTO v_n FROM public.typical_quantities WHERE usable_quantity IS NULL AND hold_reason LIKE 'measured per%';
  INSERT INTO _r VALUES ('unit_mismatch_is_held', v_n = 1);

  v_res := public.typical_quantities_ingest(v_org, v_set || jsonb_build_object('result_sha256', repeat('1', 64)), '[{"spelling":"Pipe 25","unit":"m","reading":11,"status":"booked"},{"spelling":"Pipe 25 drop","unit":"no","reading":3,"status":"booked"}]');
  SELECT count(*) INTO v_n FROM public.typical_quantities WHERE code = 'PROBE-M' AND unit = 'm' AND reading = 11 AND usable_quantity IS NULL;
  INSERT INTO _r VALUES ('mixed_units_hold_the_material_total', v_n = 1);
  v_res := public.typical_quantities_ingest(v_org, v_set || jsonb_build_object('result_sha256', repeat('2', 64)), '[{"spelling":"Pipe 25","unit":"m","reading":11,"status":"booked"},{"spelling":"Box EXT","unit":"no","reading":1,"status":"booked"}]');
  SELECT (count(*) FILTER (WHERE code = 'PROBE-M' AND usable_quantity = 11)) * 10 + count(*) FILTER (WHERE rate_item_id IS NULL AND reading = 1 AND usable_quantity IS NULL AND hold_reason LIKE '%what is EXT?%')
    INTO v_n FROM public.typical_quantities;
  INSERT INTO _r VALUES ('open_spelling_is_shown_and_holds_only_itself', v_n = 11);

  PERFORM pg_temp.refused('ingest_without_lines', format('SELECT public.typical_quantities_ingest(%L, %L, ''[]'')', v_org, v_set || jsonb_build_object('result_sha256', repeat('f', 64))), ARRAY['22023']);
  PERFORM pg_temp.refused('hold_without_reason', format('SELECT public.typical_quantities_ingest(%L, %L, ''[{"spelling":"Pipe 25","unit":"m","reading":1,"status":"hold"}]'')', v_org, v_set || jsonb_build_object('result_sha256', repeat('f', 64))), ARRAY['23514']);
  SELECT count(*) INTO v_n FROM public.typical_quantity_sets WHERE result_sha256 = repeat('f', 64);
  INSERT INTO _r VALUES ('refused_ingest_leaves_nothing', v_n = 0);
  PERFORM pg_temp.refused('edit_reading', 'UPDATE public.typical_quantity_lines SET reading = 1', ARRAY['42501']);
  PERFORM pg_temp.refused('delete_set', 'DELETE FROM public.typical_quantity_sets', ARRAY['42501']);
  RESET ROLE;

  -- ── Contractor of the same org, and another org's admin ──
  FOREACH u IN ARRAY ARRAY[v_con, v_admin2] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', u::text, 'role', 'authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT (SELECT count(*) FROM public.material_spellings) + (SELECT count(*) FROM public.typical_quantity_sets)
         + (SELECT count(*) FROM public.typical_quantity_lines) + (SELECT count(*) FROM public.typical_quantities) INTO v_n;
    INSERT INTO _r VALUES ('sees_nothing:' || CASE u WHEN v_con THEN 'contractor' ELSE 'other_org_admin' END, v_n = 0);
    PERFORM pg_temp.refused('ingest:' || CASE u WHEN v_con THEN 'contractor' ELSE 'other_org_admin' END,
      format('SELECT public.typical_quantities_ingest(%L, %L, ''[{"spelling":"x","unit":"m","reading":1,"status":"booked"}]'')', v_org, v_set), ARRAY['42501']);
    RESET ROLE;
  END LOOP;

  PERFORM set_config('request.jwt.claims', '{"role":"anon"}', true);
  SET LOCAL ROLE anon;
  PERFORM pg_temp.refused('anon_read', 'SELECT count(*) FROM public.typical_quantities', ARRAY['42501']);
  RESET ROLE;

  -- ── Even postgres cannot rewrite a reading; deleting a user keeps the facts ──
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM pg_temp.refused('postgres_edit_reading', 'UPDATE public.typical_quantity_lines SET reading = 1', ARRAY['42501']);
  DELETE FROM auth.users WHERE id = v_owner;
  SELECT (SELECT count(*) FROM public.typical_quantity_sets WHERE organisation_id = v_org AND created_by IS NULL)
       + (SELECT count(*) FROM public.material_spellings WHERE organisation_id = v_org AND status = 'confirmed' AND confirmed_by IS NULL) INTO v_n;
  INSERT INTO _r VALUES ('deleting_a_user_keeps_the_records', v_n = 9);
END $$;

SELECT k AS check, v AS ok FROM _r ORDER BY k;
