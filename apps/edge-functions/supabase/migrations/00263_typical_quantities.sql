-- ---------------------------------------------------------------------------
-- Migration 00263: Typical quantities — drawing spellings and measured
-- quantities per shop size, joined to the rate library catalogue.
-- ---------------------------------------------------------------------------
-- ⚠ NUMBER: claim it at APPLY time. Re-check the ledger max(version),
-- origin/main and every OPEN PR (00260 = #307, 00261/00262 = #313/#315 when
-- written). If 00263 is taken, renumber this file and
-- scripts/db/assert-typical-quantities.sql.
--
-- WHAT.
--   public.rate_items (00231)           stays the ONE material catalogue
--   public.material_spellings           every wording used on a drawing or
--                                       bill -> one catalogue item. 'open' =
--                                       not yet confirmed, holds quantities
--   public.typical_quantity_sets        one take-off run of one typical drawing
--                                       (series, variant, size band). IMMUTABLE
--   public.typical_quantity_lines       the readings of that run. IMMUTABLE
--   public.typical_quantity_lines_current  view: the lines of the latest set
--                                       per size, each resolved to a material
--                                       with its hold reason
--   public.typical_quantities           view: one figure per size and material
--   public.typical_quantities_ingest()  one set, all or nothing
--
-- RULE. A quantity is usable only when it is proven. A line is held when the
-- take-off held it, its spelling is unknown or open, or its unit differs from
-- the item's. One spelling that is not listed at all holds the WHOLE size: it
-- could belong to any material, so no total for that size can be trusted. A
-- listed but open spelling has been looked at by a person, so it holds its own
-- line, and its material's total if it names one. Nothing drops out of the view:
-- a line without a material is its own row. A held figure shows its reading but
-- usable_quantity is NULL.
--
-- WHO. Same gate as the rate library: rate_library_can_access(org). Confirming
-- a spelling, or changing a confirmed one, is owner/admin only.
-- Policies are PERMISSIVE and per verb, FORCE RLS, no DELETE anywhere.
--
-- NO BEGIN/COMMIT: scripts/db/dry-run-migration.sh wraps this in BEGIN … ROLLBACK.
-- ---------------------------------------------------------------------------
-- @verify:begin
-- table: public.material_spellings
-- table: public.typical_quantity_sets
-- table: public.typical_quantity_lines
-- view: public.typical_quantity_lines_current
-- view: public.typical_quantities
-- function: public.material_spelling_key(text)
-- function: public.material_spellings_guard()
-- function: public.typical_quantities_immutable()
-- function: public.typical_quantities_ingest(uuid,jsonb,jsonb)
-- trigger: material_spellings_guard ON public.material_spellings
-- trigger: typical_quantity_sets_immutable ON public.typical_quantity_sets
-- trigger: typical_quantity_lines_immutable ON public.typical_quantity_lines
-- policy: material_spellings_select ON public.material_spellings PERMISSIVE
-- policy: typical_quantity_sets_select ON public.typical_quantity_sets PERMISSIVE
-- policy: typical_quantity_lines_select ON public.typical_quantity_lines PERMISSIVE
-- grant_absent: anon SELECT ON public.material_spellings
-- grant_absent: anon SELECT ON public.typical_quantity_sets
-- grant_absent: anon SELECT ON public.typical_quantity_lines
-- grant_absent: authenticated DELETE ON public.material_spellings
-- grant_absent: authenticated UPDATE ON public.typical_quantity_sets
-- grant_absent: authenticated DELETE ON public.typical_quantity_sets
-- grant_absent: authenticated UPDATE ON public.typical_quantity_lines
-- grant_absent: authenticated DELETE ON public.typical_quantity_lines
-- grant_absent: anon EXECUTE ON public.typical_quantities_ingest(uuid,jsonb,jsonb)
-- sql: (SELECT bool_and(c.relrowsecurity AND c.relforcerowsecurity) FROM pg_class c WHERE c.oid IN ('public.material_spellings'::regclass, 'public.typical_quantity_sets'::regclass, 'public.typical_quantity_lines'::regclass))
-- sql: (SELECT count(*) = 0 FROM pg_policy WHERE polrelid IN ('public.material_spellings'::regclass, 'public.typical_quantity_sets'::regclass, 'public.typical_quantity_lines'::regclass) AND (polcmd IN ('d', '*') OR NOT polpermissive))
-- sql: (SELECT bool_and(reloptions::text LIKE '%security_invoker=true%') FROM pg_class WHERE oid IN ('public.typical_quantity_lines_current'::regclass, 'public.typical_quantities'::regclass))
-- sql: (SELECT bool_and(NOT p.prosecdef) FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('material_spelling_key', 'material_spellings_guard', 'typical_quantities_immutable', 'typical_quantities_ingest'))
-- behaviour: scripts/db/assert-typical-quantities.sql — every row ok
-- @verify:end

-- ── 1. Spellings ────────────────────────────────────────────────────────────
-- Case and spacing never distinguish two materials; every other character may.
CREATE OR REPLACE FUNCTION public.material_spelling_key(p_spelling text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT lower(btrim(regexp_replace(p_spelling, '\s+', ' ', 'g')))
$$;
REVOKE ALL ON FUNCTION public.material_spelling_key(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.material_spelling_key(text) TO authenticated, service_role;

CREATE TABLE public.material_spellings (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organisation_id  uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
  spelling         text NOT NULL CHECK (btrim(spelling) <> ''),
  spelling_key     text NOT NULL GENERATED ALWAYS AS (public.material_spelling_key(spelling)) STORED,
  rate_item_id     uuid,
  status           text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'confirmed')),
  basis            text NOT NULL CHECK (btrim(basis) <> ''),   -- why it is confirmed, or the open question
  confirmed_by     uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  confirmed_at     timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT material_spellings_org_key UNIQUE (organisation_id, spelling_key),
  CONSTRAINT material_spellings_item_fk FOREIGN KEY (organisation_id, rate_item_id) REFERENCES public.rate_items(organisation_id, id),
  CONSTRAINT material_spellings_confirmed_has_item CHECK (status = 'open' OR rate_item_id IS NOT NULL)
);
CREATE INDEX material_spellings_item_idx ON public.material_spellings (organisation_id, rate_item_id);

CREATE OR REPLACE FUNCTION public.material_spellings_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    -- The auth.users ON DELETE SET NULL action: the fact stays, the name goes.
    IF NEW.confirmed_by IS NULL AND OLD.confirmed_by IS NOT NULL
       AND (to_jsonb(NEW) - 'confirmed_by') = (to_jsonb(OLD) - 'confirmed_by') THEN
      RETURN NEW;
    END IF;
    IF NEW.organisation_id <> OLD.organisation_id OR NEW.spelling <> OLD.spelling THEN
      RAISE EXCEPTION 'material_spellings: organisation and spelling are immutable' USING ERRCODE = '42501';
    END IF;
    NEW.created_at := OLD.created_at;
  END IF;
  NEW.updated_at := now();
  IF auth.uid() IS NOT NULL
     AND (NEW.status = 'confirmed' OR (TG_OP = 'UPDATE' AND OLD.status = 'confirmed'))
     AND NOT public.rate_library_is_admin(NEW.organisation_id) THEN
    RAISE EXCEPTION 'material_spellings: only an owner or admin confirms or changes a confirmed spelling' USING ERRCODE = '42501';
  END IF;
  IF NEW.status = 'confirmed' THEN
    NEW.confirmed_by := COALESCE(auth.uid(), NEW.confirmed_by); NEW.confirmed_at := now();
  ELSE
    NEW.confirmed_by := NULL; NEW.confirmed_at := NULL;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.material_spellings_guard() FROM PUBLIC, anon;
CREATE TRIGGER material_spellings_guard BEFORE INSERT OR UPDATE ON public.material_spellings
  FOR EACH ROW EXECUTE FUNCTION public.material_spellings_guard();

-- ── 2. Take-off sets and lines (immutable: a correction is a new set) ───────
CREATE TABLE public.typical_quantity_sets (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seq              bigint GENERATED ALWAYS AS IDENTITY,          -- the latest set of a size is the highest seq
  organisation_id  uuid NOT NULL REFERENCES public.organisations(id) ON DELETE CASCADE,
  series           text NOT NULL CHECK (btrim(series) <> ''),    -- e.g. 'line_shop'
  variant          text NOT NULL CHECK (btrim(variant) <> ''),   -- e.g. 'with_trunking'
  area_from_m2     integer NOT NULL CHECK (area_from_m2 >= 0),
  area_to_m2       integer NOT NULL,
  drawing          text NOT NULL CHECK (btrim(drawing) <> ''),
  drawing_sha256   text NOT NULL CHECK (drawing_sha256 ~ '^[0-9a-f]{64}$'),
  result_sha256    text NOT NULL CHECK (result_sha256 ~ '^[0-9a-f]{64}$'),  -- of the take-off result file
  created_by       uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT typical_quantity_sets_band CHECK (area_to_m2 > area_from_m2),
  UNIQUE (organisation_id, id)
);
CREATE INDEX typical_quantity_sets_latest_idx
  ON public.typical_quantity_sets (organisation_id, series, variant, area_from_m2, area_to_m2, seq DESC);

CREATE TABLE public.typical_quantity_lines (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organisation_id  uuid NOT NULL,
  set_id           uuid NOT NULL,
  spelling         text NOT NULL CHECK (btrim(spelling) <> ''),
  spelling_key     text NOT NULL GENERATED ALWAYS AS (public.material_spelling_key(spelling)) STORED,
  unit             text NOT NULL CHECK (btrim(unit) <> ''),
  reading          numeric(16,3) NOT NULL CHECK (reading >= 0),
  status           text NOT NULL CHECK (status IN ('booked', 'hold')),
  reason           text,
  CONSTRAINT typical_quantity_lines_set_fk FOREIGN KEY (organisation_id, set_id) REFERENCES public.typical_quantity_sets(organisation_id, id) ON DELETE CASCADE,
  CONSTRAINT typical_quantity_lines_hold_has_reason CHECK (status = 'booked' OR btrim(COALESCE(reason, '')) <> ''),
  UNIQUE (set_id, spelling_key)
);

CREATE OR REPLACE FUNCTION public.typical_quantities_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF auth.uid() IS NOT NULL THEN NEW.created_by := auth.uid(); NEW.created_at := now(); END IF;
    RETURN NEW;
  END IF;
  IF TG_TABLE_NAME = 'typical_quantity_sets' AND to_jsonb(NEW)->>'created_by' IS NULL AND to_jsonb(OLD)->>'created_by' IS NOT NULL
     AND (to_jsonb(NEW) - 'created_by') = (to_jsonb(OLD) - 'created_by') THEN
    RETURN NEW;  -- the auth.users ON DELETE SET NULL action
  END IF;
  RAISE EXCEPTION '%: a take-off result is immutable, record a new set instead', TG_TABLE_NAME USING ERRCODE = '42501';
END $$;
REVOKE ALL ON FUNCTION public.typical_quantities_immutable() FROM PUBLIC, anon;
CREATE TRIGGER typical_quantity_sets_immutable BEFORE INSERT OR UPDATE ON public.typical_quantity_sets
  FOR EACH ROW EXECUTE FUNCTION public.typical_quantities_immutable();
CREATE TRIGGER typical_quantity_lines_immutable BEFORE UPDATE ON public.typical_quantity_lines
  FOR EACH ROW EXECUTE FUNCTION public.typical_quantities_immutable();

-- ── 3. Views (invoker rights: the caller's RLS applies) ─────────────────────
CREATE VIEW public.typical_quantity_lines_current WITH (security_invoker = true) AS
  WITH latest AS (
    SELECT DISTINCT ON (organisation_id, series, variant, area_from_m2, area_to_m2) *
      FROM public.typical_quantity_sets
     ORDER BY organisation_id, series, variant, area_from_m2, area_to_m2, seq DESC
  ), resolved AS (
    SELECT s.organisation_id, s.series, s.variant, s.area_from_m2, s.area_to_m2, s.id AS set_id, s.drawing, s.drawing_sha256,
           l.id AS line_id, l.spelling, l.unit, l.reading, i.id AS rate_item_id, i.code, i.description, i.unit AS item_unit,
           m.id IS NULL AS unlisted,
           CASE WHEN l.status = 'hold'            THEN l.reason
                WHEN m.id IS NULL                 THEN 'spelling is not listed'
                WHEN m.status = 'open'            THEN 'spelling is open: ' || m.basis
                WHEN NOT i.is_active              THEN 'material is no longer active'
                WHEN i.unit <> lower(l.unit)      THEN 'measured per ' || l.unit || ' but the material is per ' || i.unit
           END AS own_reason
      FROM latest s
      JOIN public.typical_quantity_lines l ON l.set_id = s.id
      LEFT JOIN public.material_spellings m ON m.organisation_id = s.organisation_id AND m.spelling_key = l.spelling_key
      LEFT JOIN public.rate_items i ON i.organisation_id = m.organisation_id AND i.id = m.rate_item_id
  )
  SELECT r.organisation_id, r.series, r.variant, r.area_from_m2, r.area_to_m2, r.set_id, r.drawing, r.drawing_sha256,
         r.line_id, r.spelling, r.unit, r.reading, r.rate_item_id, r.code, r.description, r.item_unit,
         COALESCE(r.own_reason,
                  CASE WHEN bool_or(r.unlisted) OVER (PARTITION BY r.set_id)
                       THEN 'another spelling on this drawing is not listed' END) AS hold_reason
    FROM resolved r;

-- One row per material (or per spelling that names none yet), in the material's
-- own unit. A line in another unit is never added into the reading, but it holds
-- the total: leaving it out would understate the material.
CREATE VIEW public.typical_quantities WITH (security_invoker = true) AS
  SELECT organisation_id, series, variant, area_from_m2, area_to_m2, set_id, rate_item_id, code,
         COALESCE(description, spelling) AS description,
         COALESCE(item_unit, unit) AS unit,
         sum(reading) FILTER (WHERE item_unit IS NULL OR item_unit = lower(unit)) AS reading,
         CASE WHEN count(hold_reason) = 0 THEN sum(reading) END AS usable_quantity,
         string_agg(DISTINCT hold_reason, ' / ') AS hold_reason
    FROM public.typical_quantity_lines_current
   GROUP BY organisation_id, series, variant, area_from_m2, area_to_m2, set_id, rate_item_id, code,
            COALESCE(description, spelling), COALESCE(item_unit, unit);

-- ── 4. RLS and grants ───────────────────────────────────────────────────────
ALTER TABLE public.material_spellings     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.typical_quantity_sets  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.typical_quantity_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.material_spellings     FORCE ROW LEVEL SECURITY;
ALTER TABLE public.typical_quantity_sets  FORCE ROW LEVEL SECURITY;
ALTER TABLE public.typical_quantity_lines FORCE ROW LEVEL SECURITY;

CREATE POLICY material_spellings_select ON public.material_spellings FOR SELECT TO authenticated USING (public.rate_library_can_access(organisation_id));
CREATE POLICY material_spellings_insert ON public.material_spellings FOR INSERT TO authenticated WITH CHECK (public.rate_library_can_access(organisation_id));
CREATE POLICY material_spellings_update ON public.material_spellings FOR UPDATE TO authenticated
  USING (public.rate_library_can_access(organisation_id)) WITH CHECK (public.rate_library_can_access(organisation_id));
CREATE POLICY typical_quantity_sets_select ON public.typical_quantity_sets FOR SELECT TO authenticated USING (public.rate_library_can_access(organisation_id));
CREATE POLICY typical_quantity_sets_insert ON public.typical_quantity_sets FOR INSERT TO authenticated WITH CHECK (public.rate_library_can_access(organisation_id));
CREATE POLICY typical_quantity_lines_select ON public.typical_quantity_lines FOR SELECT TO authenticated USING (public.rate_library_can_access(organisation_id));
CREATE POLICY typical_quantity_lines_insert ON public.typical_quantity_lines FOR INSERT TO authenticated WITH CHECK (public.rate_library_can_access(organisation_id));

REVOKE ALL ON public.material_spellings, public.typical_quantity_sets, public.typical_quantity_lines,
              public.typical_quantity_lines_current, public.typical_quantities FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.material_spellings TO authenticated;
GRANT SELECT, INSERT ON public.typical_quantity_sets, public.typical_quantity_lines TO authenticated;
GRANT SELECT ON public.typical_quantity_lines_current, public.typical_quantities TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.material_spellings TO service_role;
GRANT SELECT, INSERT ON public.typical_quantity_sets, public.typical_quantity_lines TO service_role;
GRANT SELECT ON public.typical_quantity_lines_current, public.typical_quantities TO service_role;
REVOKE UPDATE, DELETE, TRUNCATE ON public.typical_quantity_sets, public.typical_quantity_lines FROM service_role;

-- ── 5. Atomic ingest (one drawing's result, all or nothing) ─────────────────
-- Returns already = true, writing nothing, when the latest set of that size came
-- from the same result file.
CREATE OR REPLACE FUNCTION public.typical_quantities_ingest(p_org uuid, p_set jsonb, p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = '' AS $$
DECLARE v_set uuid; v_result text; v_n int;
BEGIN
  IF COALESCE(jsonb_array_length(p_lines), 0) = 0 THEN
    RAISE EXCEPTION 'typical_quantities_ingest: the result has no lines' USING ERRCODE = '22023';
  END IF;
  -- Two runs of the same size must not interleave: the later one is the latest.
  PERFORM pg_advisory_xact_lock(hashtextextended(concat_ws('|', p_org, p_set->>'series', p_set->>'variant', p_set->>'area_from_m2', p_set->>'area_to_m2'), 0));
  SELECT s.id, s.result_sha256 INTO v_set, v_result FROM public.typical_quantity_sets s
   WHERE s.organisation_id = p_org AND s.series = p_set->>'series' AND s.variant = p_set->>'variant'
     AND s.area_from_m2 = (p_set->>'area_from_m2')::int AND s.area_to_m2 = (p_set->>'area_to_m2')::int
   ORDER BY s.seq DESC LIMIT 1;
  IF v_result = p_set->>'result_sha256' THEN
    RETURN jsonb_build_object('already', true, 'set_id', v_set);
  END IF;
  INSERT INTO public.typical_quantity_sets (organisation_id, series, variant, area_from_m2, area_to_m2, drawing, drawing_sha256, result_sha256)
  VALUES (p_org, p_set->>'series', p_set->>'variant', (p_set->>'area_from_m2')::int, (p_set->>'area_to_m2')::int,
          p_set->>'drawing', p_set->>'drawing_sha256', p_set->>'result_sha256')
  RETURNING id INTO v_set;
  INSERT INTO public.typical_quantity_lines (organisation_id, set_id, spelling, unit, reading, status, reason)
  SELECT p_org, v_set, l.spelling, l.unit, l.reading, l.status, NULLIF(btrim(l.reason), '')
    FROM jsonb_to_recordset(p_lines) AS l(spelling text, unit text, reading numeric, status text, reason text);
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN jsonb_build_object('already', false, 'set_id', v_set, 'lines', v_n);
END $$;
REVOKE ALL ON FUNCTION public.typical_quantities_ingest(uuid, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.typical_quantities_ingest(uuid, jsonb, jsonb) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
