-- Enable necessary extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- ENUMS
CREATE TYPE app_mode AS ENUM ('basic', 'advanced');
CREATE TYPE layer_type AS ENUM ('main', 'character', 'subplot', 'theme', 'custom');
CREATE TYPE relationship_type AS ENUM ('parent', 'sibling', 'spouse', 'friend', 'enemy', 'mentor', 'rival', 'other');
CREATE TYPE place_type AS ENUM ('city', 'town', 'village', 'building', 'room', 'country', 'region', 'world', 'other');

-- PROFILES
CREATE TABLE profiles (
  id              UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  username        TEXT UNIQUE,
  display_name    TEXT,
  avatar_url      TEXT,
  app_mode        app_mode    NOT NULL DEFAULT 'basic',
  -- 'sync', 'classic-light', 'classic-dark' or 'cyberpunk'. Ids of removed
  -- themes are mapped by normalizeThemeSetting() (lib/themes.ts).
  theme           TEXT        NOT NULL DEFAULT 'sync',
  sound_enabled   BOOLEAN     NOT NULL DEFAULT TRUE,
  sound_volume    SMALLINT    NOT NULL DEFAULT 70,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Auto-create profile on sign-up
CREATE OR REPLACE FUNCTION handle_new_user()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO public.profiles (id, display_name, avatar_url)
  VALUES (
    NEW.id,
    -- Cut to 80 characters (profiles_display_name_length), so a long name
    -- from a direct sign-up call is shortened instead of failing the sign-up.
    left(COALESCE(NEW.raw_user_meta_data->>'full_name', split_part(NEW.email, '@', 1)), 80),
    NEW.raw_user_meta_data->>'avatar_url'
  );
  RETURN NEW;
END;
$$;

CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION handle_new_user();

-- PROJECT FOLDERS
CREATE TABLE project_folders (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  owner_id    UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  position    INTEGER NOT NULL DEFAULT 0,
  collapsed   BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- PROJECTS
CREATE TABLE projects (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  owner_id        UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  folder_id       UUID REFERENCES project_folders(id) ON DELETE SET NULL,
  title           TEXT NOT NULL,
  description     TEXT,
  cover_image_url TEXT,
  mode            app_mode NOT NULL DEFAULT 'basic',
  settings        JSONB NOT NULL DEFAULT '{}',
  timeline_start  DATE,
  timeline_end    DATE,
  archived        BOOLEAN NOT NULL DEFAULT FALSE,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Auto-seed default statuses on project creation, so status_id always
-- has something to attach to (mirrors handle_new_user above).
CREATE OR REPLACE FUNCTION seed_default_statuses()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO statuses (project_id, name, color, is_default, position) VALUES
    (NEW.id, 'Draft',   '#71717a', TRUE,  0),
    (NEW.id, 'Outline', '#6366F1', FALSE, 1),
    (NEW.id, 'Written', '#F59E0B', FALSE, 2),
    (NEW.id, 'Revised', '#8B5CF6', FALSE, 3),
    (NEW.id, 'Final',   '#10B981', FALSE, 4);
  RETURN NEW;
END;
$$;

CREATE TRIGGER on_project_created_seed_statuses
  AFTER INSERT ON projects
  FOR EACH ROW EXECUTE FUNCTION seed_default_statuses();

-- LAYER GROUPS
CREATE TABLE layer_groups (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  color       TEXT,
  position    INTEGER NOT NULL DEFAULT 0,
  collapsed   BOOLEAN NOT NULL DEFAULT FALSE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- LAYERS
CREATE TABLE layers (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  group_id    UUID REFERENCES layer_groups(id) ON DELETE SET NULL,
  name        TEXT NOT NULL,
  type        layer_type NOT NULL DEFAULT 'custom',
  color       TEXT NOT NULL DEFAULT '#6366F1',
  position    INTEGER NOT NULL DEFAULT 0,
  visible     BOOLEAN NOT NULL DEFAULT TRUE,
  locked      BOOLEAN NOT NULL DEFAULT FALSE,
  metadata    JSONB NOT NULL DEFAULT '{}',
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- CHARACTERS
CREATE TABLE characters (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  role        TEXT,
  description TEXT,
  color       TEXT,
  avatar_url  TEXT,
  notes       TEXT,
  custom_fields JSONB NOT NULL DEFAULT '{}',
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  -- Among siblings, 1 = oldest; null = not set (the family tree's Arrange
  -- puts those after the set ones). Kept last to match where ADD COLUMN puts it.
  birth_order INTEGER
);

-- PLACES
CREATE TABLE places (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  type        place_type NOT NULL DEFAULT 'other',
  color       TEXT,
  description JSONB NOT NULL DEFAULT '{}',
  notes       JSONB NOT NULL DEFAULT '{}',
  image_url   TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- STATUSES (per-project customizable, replaces the old event_status enum)
CREATE TABLE statuses (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  color       TEXT NOT NULL DEFAULT '#71717a',
  is_default  BOOLEAN NOT NULL DEFAULT FALSE,
  position    INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- EVENTS
-- chapter_id was live, indexed (idx_events_chapter below) and used
-- throughout the app, but missing from this CREATE TABLE — the one gap in
-- an otherwise fully-tracked table. Reconstructed against
-- information_schema/pg_catalog rather than inferred: UUID, nullable, no
-- default. Declared as a plain column here (not `REFERENCES chapters(id)`
-- inline) because chapters is created later in this file; the FK itself is
-- added further down, once chapters exists — see the comment there.
CREATE TABLE events (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id      UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  layer_id        UUID NOT NULL REFERENCES layers(id) ON DELETE CASCADE,
  chapter_id      UUID,
  title           TEXT NOT NULL,
  description     TEXT,
  notes           TEXT,
  start_date      DATE,
  end_date        DATE,
  position        FLOAT NOT NULL DEFAULT 0,
  duration        FLOAT NOT NULL DEFAULT 0,
  color           TEXT,
  icon            TEXT,
  status_id       UUID NOT NULL REFERENCES statuses(id) ON DELETE RESTRICT,
  tension_level   SMALLINT CHECK (tension_level BETWEEN 0 AND 10),
  word_count      INTEGER,
  custom_fields   JSONB NOT NULL DEFAULT '{}',
  attachments     JSONB NOT NULL DEFAULT '[]',
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- OUTLINES
CREATE TABLE outlines (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL DEFAULT 'Outline',
  position    FLOAT NOT NULL DEFAULT 0,
  content     JSONB NOT NULL DEFAULT '{}',
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- EVENT <-> CHARACTER
CREATE TABLE event_characters (
  event_id     UUID NOT NULL REFERENCES events(id) ON DELETE CASCADE,
  character_id UUID NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
  role         TEXT,
  PRIMARY KEY (event_id, character_id)
);

-- EVENT <-> PLACE
CREATE TABLE event_places (
  event_id  UUID NOT NULL REFERENCES events(id) ON DELETE CASCADE,
  place_id  UUID NOT NULL REFERENCES places(id) ON DELETE CASCADE,
  PRIMARY KEY (event_id, place_id)
);

-- DEPENDENCIES
CREATE TABLE event_dependencies (
  id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id    UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  source_id     UUID NOT NULL REFERENCES events(id) ON DELETE CASCADE,
  target_id     UUID NOT NULL REFERENCES events(id) ON DELETE CASCADE,
  label         TEXT,
  style         TEXT NOT NULL DEFAULT 'solid',
  color         TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT no_self_dependency CHECK (source_id <> target_id),
  UNIQUE (source_id, target_id)
);

-- CHARACTER RELATIONSHIPS
CREATE TABLE character_relationships (
  id                   UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id           UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  source_character_id  UUID NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
  target_character_id  UUID NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
  relationship_type    relationship_type NOT NULL,
  relationship_label   TEXT,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT no_self_relationship CHECK (source_character_id <> target_character_id)
);

-- FAMILY TREES
CREATE TABLE family_trees (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  name        TEXT NOT NULL,
  position    INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- FAMILY TREE MEMBERS
CREATE TABLE family_tree_members (
  tree_id       UUID NOT NULL REFERENCES family_trees(id) ON DELETE CASCADE,
  character_id  UUID NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
  x             FLOAT NOT NULL DEFAULT 0,
  y             FLOAT NOT NULL DEFAULT 0,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (tree_id, character_id)
);

-- CHAPTERS (timeline columns; also the grouping unit for panels)
-- Reverse-engineered from the live database — this table was created via the
-- Supabase dashboard and was never tracked here, so schema.sql couldn't
-- recreate it. Columns, RLS and the FK delete rule below were each confirmed
-- against information_schema/pg_catalog rather than inferred. Note there is
-- deliberately no updated_at column and no updated_at trigger, matching live.
CREATE TABLE chapters (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  title       TEXT NOT NULL,
  position    INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Chapter detail fields. Kept as an ALTER rather than folded into the CREATE
-- above so this doubles as the migration for existing databases, where the
-- table already exists without them — running the file top to bottom still
-- produces the same final shape. description matches the Tiptap-document
-- pattern used by outlines.content and places.description/notes;
-- pov_character_id nulls out rather than cascading so deleting a character
-- doesn't take the chapter with it. word_count was added alongside these but
-- never got a UI and was dropped again — no ADD COLUMN for it here.
ALTER TABLE chapters
  ADD COLUMN description      JSONB NOT NULL DEFAULT '{}',
  ADD COLUMN pov_character_id UUID REFERENCES characters(id) ON DELETE SET NULL;

-- Chapter visibility toggle, mirroring layers.visible exactly (same type and
-- default) — see the Timeline chapter-visibility feature. DEFAULT TRUE keeps
-- every existing chapter visible on migration, no surprise disappearances.
ALTER TABLE chapters
  ADD COLUMN visible BOOLEAN NOT NULL DEFAULT TRUE;

-- Deferred from CREATE TABLE events above, which runs before chapters exists
-- in this file. ON DELETE SET NULL confirmed against pg_constraint: deleting
-- a chapter detaches its events rather than deleting or blocking them.
ALTER TABLE events ADD CONSTRAINT events_chapter_id_fkey
  FOREIGN KEY (chapter_id) REFERENCES chapters(id) ON DELETE SET NULL;

-- CHAPTER LINKS ("continues from" — chapter_id inherits/continues from
-- continues_from_chapter_id; not restricted to adjacent chapters, and a
-- chapter can have multiple continues_from links for converging storylines)
CREATE TABLE chapter_links (
  id                        UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id                UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  chapter_id                UUID NOT NULL REFERENCES chapters(id) ON DELETE CASCADE,
  continues_from_chapter_id UUID NOT NULL REFERENCES chapters(id) ON DELETE CASCADE,
  created_at                TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT no_self_chapter_link CHECK (chapter_id <> continues_from_chapter_id),
  UNIQUE (chapter_id, continues_from_chapter_id)
);

-- PANELS (manga-style storyboard grid, one row per panel within a chapter)
CREATE TABLE panels (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  project_id  UUID NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
  chapter_id  UUID NOT NULL REFERENCES chapters(id) ON DELETE CASCADE,
  position    FLOAT NOT NULL DEFAULT 0,
  image_url   TEXT,
  caption     TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- LENGTH AND SIZE LIMITS
-- The same limits the server actions check (LIMITS in lib/validation.ts),
-- held here too so they apply to writes that don't come through the app (a
-- direct call to the Data API with a user's own session). Keep the two in
-- step. Where SQL can't measure exactly as the app does, the rule here is
-- looser, never stricter, so nothing the app accepts is turned away:
-- char_length counts an emoji as 1 where the app counts 2; btrim strips only
-- spaces where the app's trim strips all whitespace; and documents are
-- measured as jsonb's text, which adds a space after every ':' and ',', so
-- their byte limits are 1.5 times the app's (900 KB -> 1,382,400 bytes for
-- outlines, 200 KB -> 307,200 for place documents). Nulls pass, as in the
-- app. Colors are the picker's #rrggbb. Image paths aren't checked: older
-- rows keep paths from before random file names.
ALTER TABLE projects
  ADD CONSTRAINT projects_title_not_blank CHECK (btrim(title) <> ''),
  ADD CONSTRAINT projects_title_length CHECK (char_length(title) <= 200),
  ADD CONSTRAINT projects_description_length CHECK (char_length(description) <= 2000);
ALTER TABLE chapters
  ADD CONSTRAINT chapters_title_not_blank CHECK (btrim(title) <> ''),
  ADD CONSTRAINT chapters_title_length CHECK (char_length(title) <= 200);
ALTER TABLE events
  ADD CONSTRAINT events_title_not_blank CHECK (btrim(title) <> ''),
  ADD CONSTRAINT events_title_length CHECK (char_length(title) <= 200),
  ADD CONSTRAINT events_description_length CHECK (char_length(description) <= 200000),
  ADD CONSTRAINT events_notes_length CHECK (char_length(notes) <= 200000),
  ADD CONSTRAINT events_color_hex CHECK (color ~* '^#[0-9a-f]{6}$');
ALTER TABLE layers
  ADD CONSTRAINT layers_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT layers_name_length CHECK (char_length(name) <= 200),
  ADD CONSTRAINT layers_color_hex CHECK (color ~* '^#[0-9a-f]{6}$');
ALTER TABLE outlines
  ADD CONSTRAINT outlines_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT outlines_name_length CHECK (char_length(name) <= 200),
  ADD CONSTRAINT outlines_content_object CHECK (jsonb_typeof(content) = 'object'),
  ADD CONSTRAINT outlines_content_size CHECK (octet_length(content::text) <= 1382400);
ALTER TABLE characters
  ADD CONSTRAINT characters_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT characters_name_length CHECK (char_length(name) <= 200),
  ADD CONSTRAINT characters_description_length CHECK (char_length(description) <= 200000),
  ADD CONSTRAINT characters_notes_length CHECK (char_length(notes) <= 200000),
  ADD CONSTRAINT characters_role_length CHECK (char_length(role) <= 100),
  ADD CONSTRAINT characters_color_hex CHECK (color ~* '^#[0-9a-f]{6}$'),
  ADD CONSTRAINT characters_birth_order_range CHECK (birth_order BETWEEN 1 AND 999);
ALTER TABLE places
  ADD CONSTRAINT places_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT places_name_length CHECK (char_length(name) <= 200),
  ADD CONSTRAINT places_description_object CHECK (jsonb_typeof(description) = 'object'),
  ADD CONSTRAINT places_description_size CHECK (octet_length(description::text) <= 307200),
  ADD CONSTRAINT places_notes_object CHECK (jsonb_typeof(notes) = 'object'),
  ADD CONSTRAINT places_notes_size CHECK (octet_length(notes::text) <= 307200),
  ADD CONSTRAINT places_color_hex CHECK (color ~* '^#[0-9a-f]{6}$');
ALTER TABLE family_trees
  ADD CONSTRAINT family_trees_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT family_trees_name_length CHECK (char_length(name) <= 200);
ALTER TABLE project_folders
  ADD CONSTRAINT project_folders_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT project_folders_name_length CHECK (char_length(name) <= 100);
ALTER TABLE statuses
  ADD CONSTRAINT statuses_name_not_blank CHECK (btrim(name) <> ''),
  ADD CONSTRAINT statuses_name_length CHECK (char_length(name) <= 50),
  ADD CONSTRAINT statuses_color_hex CHECK (color ~* '^#[0-9a-f]{6}$');
ALTER TABLE profiles
  ADD CONSTRAINT profiles_display_name_length CHECK (char_length(display_name) <= 80),
  ADD CONSTRAINT profiles_sound_volume_range CHECK (sound_volume BETWEEN 0 AND 100);
ALTER TABLE character_relationships
  ADD CONSTRAINT character_relationships_relationship_label_length CHECK (char_length(relationship_label) <= 100);
ALTER TABLE panels
  ADD CONSTRAINT panels_caption_length CHECK (char_length(caption) <= 500);
ALTER TABLE family_tree_members
  ADD CONSTRAINT family_tree_members_x_range CHECK (x BETWEEN -100000 AND 100000),
  ADD CONSTRAINT family_tree_members_y_range CHECK (y BETWEEN -100000 AND 100000);

-- INDEXES
CREATE INDEX idx_projects_owner     ON projects(owner_id);
CREATE INDEX idx_projects_archived  ON projects(owner_id, archived);
CREATE INDEX idx_projects_folder    ON projects(folder_id);
CREATE INDEX idx_project_folders_owner ON project_folders(owner_id);
CREATE INDEX idx_layers_project     ON layers(project_id);
CREATE INDEX idx_layers_position    ON layers(project_id, position);
CREATE INDEX idx_layers_group       ON layers(group_id);
CREATE INDEX idx_events_project     ON events(project_id);
CREATE INDEX idx_events_layer       ON events(layer_id);
CREATE INDEX idx_events_chapter     ON events(chapter_id);
CREATE INDEX idx_events_position    ON events(layer_id, position);
CREATE INDEX idx_events_dates       ON events(project_id, start_date, end_date);
CREATE INDEX idx_events_custom      ON events USING GIN(custom_fields);
CREATE INDEX idx_events_status_id   ON events(project_id, status_id);
CREATE INDEX idx_statuses_project   ON statuses(project_id);
CREATE UNIQUE INDEX idx_statuses_one_default_per_project
  ON statuses(project_id) WHERE is_default;
CREATE INDEX idx_characters_project ON characters(project_id);
CREATE INDEX idx_ec_event           ON event_characters(event_id);
CREATE INDEX idx_ec_character       ON event_characters(character_id);
CREATE INDEX idx_places_project     ON places(project_id);
CREATE INDEX idx_ep_event           ON event_places(event_id);
CREATE INDEX idx_ep_place           ON event_places(place_id);
CREATE INDEX idx_deps_project       ON event_dependencies(project_id);
CREATE INDEX idx_deps_source        ON event_dependencies(source_id);
CREATE INDEX idx_deps_target        ON event_dependencies(target_id);
CREATE INDEX idx_lg_project         ON layer_groups(project_id);
CREATE INDEX idx_cr_project         ON character_relationships(project_id);
CREATE INDEX idx_cr_source          ON character_relationships(source_character_id);
CREATE INDEX idx_cr_target          ON character_relationships(target_character_id);
CREATE INDEX idx_ft_project         ON family_trees(project_id);
CREATE INDEX idx_ftm_tree           ON family_tree_members(tree_id);
CREATE INDEX idx_ftm_character      ON family_tree_members(character_id);
CREATE INDEX idx_cl_project         ON chapter_links(project_id);
CREATE INDEX idx_cl_chapter         ON chapter_links(chapter_id);
CREATE INDEX idx_cl_continues_from  ON chapter_links(continues_from_chapter_id);
CREATE INDEX idx_panels_chapter     ON panels(chapter_id, position);

-- UPDATED_AT TRIGGER
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$;

CREATE TRIGGER set_updated_at_profiles
  BEFORE UPDATE ON profiles
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_projects
  BEFORE UPDATE ON projects
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_layers
  BEFORE UPDATE ON layers
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_statuses
  BEFORE UPDATE ON statuses
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_events
  BEFORE UPDATE ON events
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_characters
  BEFORE UPDATE ON characters
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_outlines
  BEFORE UPDATE ON outlines
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_family_trees
  BEFORE UPDATE ON family_trees
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_places
  BEFORE UPDATE ON places
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

CREATE TRIGGER set_updated_at_panels
  BEFORE UPDATE ON panels
  FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

-- ROW LEVEL SECURITY
ALTER TABLE profiles              ENABLE ROW LEVEL SECURITY;
ALTER TABLE project_folders       ENABLE ROW LEVEL SECURITY;
ALTER TABLE projects              ENABLE ROW LEVEL SECURITY;
ALTER TABLE layer_groups          ENABLE ROW LEVEL SECURITY;
ALTER TABLE layers                ENABLE ROW LEVEL SECURITY;
ALTER TABLE statuses              ENABLE ROW LEVEL SECURITY;
ALTER TABLE events                ENABLE ROW LEVEL SECURITY;
ALTER TABLE outlines              ENABLE ROW LEVEL SECURITY;
ALTER TABLE characters            ENABLE ROW LEVEL SECURITY;
ALTER TABLE event_characters      ENABLE ROW LEVEL SECURITY;
ALTER TABLE places                ENABLE ROW LEVEL SECURITY;
ALTER TABLE event_places          ENABLE ROW LEVEL SECURITY;
ALTER TABLE event_dependencies    ENABLE ROW LEVEL SECURITY;
ALTER TABLE character_relationships ENABLE ROW LEVEL SECURITY;
ALTER TABLE family_trees          ENABLE ROW LEVEL SECURITY;
ALTER TABLE family_tree_members   ENABLE ROW LEVEL SECURITY;
ALTER TABLE chapters              ENABLE ROW LEVEL SECURITY;
ALTER TABLE chapter_links         ENABLE ROW LEVEL SECURITY;
ALTER TABLE panels                ENABLE ROW LEVEL SECURITY;

-- PROFILES RLS
CREATE POLICY "Users can view their own profile"
  ON profiles FOR SELECT USING (auth.uid() = id);
CREATE POLICY "Users can update their own profile"
  ON profiles FOR UPDATE USING (auth.uid() = id);

-- PROJECT FOLDERS RLS
CREATE POLICY "Users can view their own project folders"
  ON project_folders FOR SELECT USING (auth.uid() = owner_id);
CREATE POLICY "Users can insert their own project folders"
  ON project_folders FOR INSERT WITH CHECK (auth.uid() = owner_id);
CREATE POLICY "Users can update their own project folders"
  ON project_folders FOR UPDATE USING (auth.uid() = owner_id);
CREATE POLICY "Users can delete their own project folders"
  ON project_folders FOR DELETE USING (auth.uid() = owner_id);

-- SAME-PROJECT REFERENCES
-- Foreign keys ignore RLS, so checking only a row's own project_id would let
-- a user point their rows at someone else's (an event at another user's
-- character, a panel at another user's chapter): nothing becomes readable,
-- but the other user's deletes would cascade into those rows, and the FK
-- error would confirm the id exists. So every INSERT policy, and every
-- UPDATE policy through an explicit WITH CHECK, also requires each
-- referenced row to be in the same project (a project's folder: the same
-- owner). The subqueries run under the caller's own RLS, so they grant no
-- new access. duplicate_project (SECURITY DEFINER) and FK cascades bypass
-- RLS, so neither is affected. A new reference column gets the same check.

-- PROJECTS RLS
CREATE POLICY "Users can view their own projects"
  ON projects FOR SELECT USING (auth.uid() = owner_id);
CREATE POLICY "Users can insert their own projects" ON projects FOR INSERT WITH CHECK (
  auth.uid() = owner_id
  AND (projects.folder_id IS NULL OR EXISTS (SELECT 1 FROM project_folders f WHERE f.id = projects.folder_id AND f.owner_id = auth.uid())));
CREATE POLICY "Users can update their own projects" ON projects FOR UPDATE USING (auth.uid() = owner_id) WITH CHECK (
  auth.uid() = owner_id
  AND (projects.folder_id IS NULL OR EXISTS (SELECT 1 FROM project_folders f WHERE f.id = projects.folder_id AND f.owner_id = auth.uid())));
CREATE POLICY "Users can delete their own projects"
  ON projects FOR DELETE USING (auth.uid() = owner_id);

-- HELPER FUNCTION
CREATE OR REPLACE FUNCTION owns_project(p_id UUID)
RETURNS BOOLEAN LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM projects WHERE id = p_id AND owner_id = auth.uid()
  );
$$;

-- LAYER GROUPS RLS
CREATE POLICY "layer_groups_select" ON layer_groups FOR SELECT USING (owns_project(project_id));
CREATE POLICY "layer_groups_insert" ON layer_groups FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "layer_groups_update" ON layer_groups FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "layer_groups_delete" ON layer_groups FOR DELETE USING (owns_project(project_id));

-- LAYERS RLS
CREATE POLICY "layers_select" ON layers FOR SELECT USING (owns_project(project_id));
CREATE POLICY "layers_insert" ON layers FOR INSERT WITH CHECK (
  owns_project(layers.project_id)
  AND (layers.group_id IS NULL OR EXISTS (SELECT 1 FROM layer_groups g WHERE g.id = layers.group_id AND g.project_id = layers.project_id)));
CREATE POLICY "layers_update" ON layers FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(layers.project_id)
  AND (layers.group_id IS NULL OR EXISTS (SELECT 1 FROM layer_groups g WHERE g.id = layers.group_id AND g.project_id = layers.project_id)));
CREATE POLICY "layers_delete" ON layers FOR DELETE USING (owns_project(project_id));

-- STATUSES RLS
CREATE POLICY "statuses_select" ON statuses FOR SELECT USING (owns_project(project_id));
CREATE POLICY "statuses_insert" ON statuses FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "statuses_update" ON statuses FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "statuses_delete" ON statuses FOR DELETE USING (owns_project(project_id));

-- EVENTS RLS
CREATE POLICY "events_select" ON events FOR SELECT USING (owns_project(project_id));
CREATE POLICY "events_insert" ON events FOR INSERT WITH CHECK (
  owns_project(events.project_id)
  AND EXISTS (SELECT 1 FROM layers l WHERE l.id = events.layer_id AND l.project_id = events.project_id)
  AND EXISTS (SELECT 1 FROM statuses s WHERE s.id = events.status_id AND s.project_id = events.project_id)
  AND (events.chapter_id IS NULL OR EXISTS (SELECT 1 FROM chapters c WHERE c.id = events.chapter_id AND c.project_id = events.project_id)));
CREATE POLICY "events_update" ON events FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(events.project_id)
  AND EXISTS (SELECT 1 FROM layers l WHERE l.id = events.layer_id AND l.project_id = events.project_id)
  AND EXISTS (SELECT 1 FROM statuses s WHERE s.id = events.status_id AND s.project_id = events.project_id)
  AND (events.chapter_id IS NULL OR EXISTS (SELECT 1 FROM chapters c WHERE c.id = events.chapter_id AND c.project_id = events.project_id)));
CREATE POLICY "events_delete" ON events FOR DELETE USING (owns_project(project_id));

-- OUTLINES RLS
CREATE POLICY "outlines_select" ON outlines FOR SELECT USING (owns_project(project_id));
CREATE POLICY "outlines_insert" ON outlines FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "outlines_update" ON outlines FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "outlines_delete" ON outlines FOR DELETE USING (owns_project(project_id));

-- CHARACTERS RLS
CREATE POLICY "characters_select" ON characters FOR SELECT USING (owns_project(project_id));
CREATE POLICY "characters_insert" ON characters FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "characters_update" ON characters FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "characters_delete" ON characters FOR DELETE USING (owns_project(project_id));

-- EVENT_CHARACTERS RLS
CREATE POLICY "ec_select" ON event_characters FOR SELECT
  USING (EXISTS (SELECT 1 FROM events e WHERE e.id = event_id AND owns_project(e.project_id)));
-- No UPDATE policy (the app never updates these rows), so INSERT is the only
-- place a reference is set: both ends must be in one project.
CREATE POLICY "ec_insert" ON event_characters FOR INSERT WITH CHECK (EXISTS (
  SELECT 1 FROM events e JOIN characters c ON c.project_id = e.project_id
  WHERE e.id = event_characters.event_id AND c.id = event_characters.character_id AND owns_project(e.project_id)));
CREATE POLICY "ec_delete" ON event_characters FOR DELETE
  USING (EXISTS (SELECT 1 FROM events e WHERE e.id = event_id AND owns_project(e.project_id)));

-- PLACES RLS
CREATE POLICY "places_select" ON places FOR SELECT USING (owns_project(project_id));
CREATE POLICY "places_insert" ON places FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "places_update" ON places FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "places_delete" ON places FOR DELETE USING (owns_project(project_id));

-- EVENT_PLACES RLS
CREATE POLICY "ep_select" ON event_places FOR SELECT
  USING (EXISTS (SELECT 1 FROM events e WHERE e.id = event_id AND owns_project(e.project_id)));
CREATE POLICY "ep_insert" ON event_places FOR INSERT WITH CHECK (EXISTS (
  SELECT 1 FROM events e JOIN places p ON p.project_id = e.project_id
  WHERE e.id = event_places.event_id AND p.id = event_places.place_id AND owns_project(e.project_id)));
CREATE POLICY "ep_delete" ON event_places FOR DELETE
  USING (EXISTS (SELECT 1 FROM events e WHERE e.id = event_id AND owns_project(e.project_id)));

-- EVENT_DEPENDENCIES RLS
CREATE POLICY "deps_select" ON event_dependencies FOR SELECT USING (owns_project(project_id));
CREATE POLICY "deps_insert" ON event_dependencies FOR INSERT WITH CHECK (
  owns_project(event_dependencies.project_id)
  AND EXISTS (SELECT 1 FROM events e WHERE e.id = event_dependencies.source_id AND e.project_id = event_dependencies.project_id)
  AND EXISTS (SELECT 1 FROM events e WHERE e.id = event_dependencies.target_id AND e.project_id = event_dependencies.project_id));
CREATE POLICY "deps_update" ON event_dependencies FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(event_dependencies.project_id)
  AND EXISTS (SELECT 1 FROM events e WHERE e.id = event_dependencies.source_id AND e.project_id = event_dependencies.project_id)
  AND EXISTS (SELECT 1 FROM events e WHERE e.id = event_dependencies.target_id AND e.project_id = event_dependencies.project_id));
CREATE POLICY "deps_delete" ON event_dependencies FOR DELETE USING (owns_project(project_id));

-- CHARACTER_RELATIONSHIPS RLS
CREATE POLICY "cr_select" ON character_relationships FOR SELECT USING (owns_project(project_id));
CREATE POLICY "cr_insert" ON character_relationships FOR INSERT WITH CHECK (
  owns_project(character_relationships.project_id)
  AND EXISTS (SELECT 1 FROM characters c WHERE c.id = character_relationships.source_character_id AND c.project_id = character_relationships.project_id)
  AND EXISTS (SELECT 1 FROM characters c WHERE c.id = character_relationships.target_character_id AND c.project_id = character_relationships.project_id));
CREATE POLICY "cr_update" ON character_relationships FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(character_relationships.project_id)
  AND EXISTS (SELECT 1 FROM characters c WHERE c.id = character_relationships.source_character_id AND c.project_id = character_relationships.project_id)
  AND EXISTS (SELECT 1 FROM characters c WHERE c.id = character_relationships.target_character_id AND c.project_id = character_relationships.project_id));
CREATE POLICY "cr_delete" ON character_relationships FOR DELETE USING (owns_project(project_id));

-- FAMILY_TREES RLS
CREATE POLICY "family_trees_select" ON family_trees FOR SELECT USING (owns_project(project_id));
CREATE POLICY "family_trees_insert" ON family_trees FOR INSERT WITH CHECK (owns_project(project_id));
CREATE POLICY "family_trees_update" ON family_trees FOR UPDATE USING (owns_project(project_id));
CREATE POLICY "family_trees_delete" ON family_trees FOR DELETE USING (owns_project(project_id));

-- FAMILY_TREE_MEMBERS RLS (ownership via family_trees.project_id)
CREATE POLICY "ftm_select" ON family_tree_members FOR SELECT
  USING (EXISTS (SELECT 1 FROM family_trees ft WHERE ft.id = tree_id AND owns_project(ft.project_id)));
CREATE POLICY "ftm_insert" ON family_tree_members FOR INSERT WITH CHECK (EXISTS (
  SELECT 1 FROM family_trees ft JOIN characters c ON c.project_id = ft.project_id
  WHERE ft.id = family_tree_members.tree_id AND c.id = family_tree_members.character_id AND owns_project(ft.project_id)));
CREATE POLICY "ftm_update" ON family_tree_members FOR UPDATE
  USING (EXISTS (SELECT 1 FROM family_trees ft WHERE ft.id = tree_id AND owns_project(ft.project_id)))
  WITH CHECK (EXISTS (
  SELECT 1 FROM family_trees ft JOIN characters c ON c.project_id = ft.project_id
  WHERE ft.id = family_tree_members.tree_id AND c.id = family_tree_members.character_id AND owns_project(ft.project_id)));
CREATE POLICY "ftm_delete" ON family_tree_members FOR DELETE
  USING (EXISTS (SELECT 1 FROM family_trees ft WHERE ft.id = tree_id AND owns_project(ft.project_id)));

-- CHAPTER_LINKS RLS
CREATE POLICY "chapter_links_select" ON chapter_links FOR SELECT USING (owns_project(project_id));
CREATE POLICY "chapter_links_insert" ON chapter_links FOR INSERT WITH CHECK (
  owns_project(chapter_links.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = chapter_links.chapter_id AND c.project_id = chapter_links.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = chapter_links.continues_from_chapter_id AND c.project_id = chapter_links.project_id));
CREATE POLICY "chapter_links_update" ON chapter_links FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(chapter_links.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = chapter_links.chapter_id AND c.project_id = chapter_links.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = chapter_links.continues_from_chapter_id AND c.project_id = chapter_links.project_id));
CREATE POLICY "chapter_links_delete" ON chapter_links FOR DELETE USING (owns_project(project_id));

-- CHAPTERS RLS
-- Already live (created via the dashboard alongside the table); recorded here
-- so a from-scratch run reproduces them.
CREATE POLICY "chapters_select" ON chapters FOR SELECT USING (owns_project(project_id));
CREATE POLICY "chapters_insert" ON chapters FOR INSERT WITH CHECK (
  owns_project(chapters.project_id)
  AND (chapters.pov_character_id IS NULL OR EXISTS (SELECT 1 FROM characters c WHERE c.id = chapters.pov_character_id AND c.project_id = chapters.project_id)));
CREATE POLICY "chapters_update" ON chapters FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(chapters.project_id)
  AND (chapters.pov_character_id IS NULL OR EXISTS (SELECT 1 FROM characters c WHERE c.id = chapters.pov_character_id AND c.project_id = chapters.project_id)));
CREATE POLICY "chapters_delete" ON chapters FOR DELETE USING (owns_project(project_id));

-- PANELS RLS
CREATE POLICY "panels_select" ON panels FOR SELECT USING (owns_project(project_id));
CREATE POLICY "panels_insert" ON panels FOR INSERT WITH CHECK (
  owns_project(panels.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = panels.chapter_id AND c.project_id = panels.project_id));
CREATE POLICY "panels_update" ON panels FOR UPDATE USING (owns_project(project_id)) WITH CHECK (
  owns_project(panels.project_id)
  AND EXISTS (SELECT 1 FROM chapters c WHERE c.id = panels.chapter_id AND c.project_id = panels.project_id));
CREATE POLICY "panels_delete" ON panels FOR DELETE USING (owns_project(project_id));

-- GRANTS
-- RLS policies control row-level access, but Postgres also requires the
-- underlying table-level privilege to be granted — RLS doesn't substitute
-- for a GRANT. Don't rely on automatic grants: from October 30, 2026
-- Supabase no longer grants Data API access to new tables.
-- Only authenticated gets data access: every policy above requires a
-- logged-in user (auth.uid() / owns_project), so anon could never see a row
-- anyway, and nothing in the app uses the service role key. Every new table
-- must add its line here, then be checked with the grants audit query
-- (pg_class.relacl via aclexplode) after running it in the SQL editor.
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE profiles TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE project_folders TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE projects TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE layer_groups TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE layers TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE characters TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE places TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE statuses TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE events TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE outlines TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE event_characters TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE event_places TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE event_dependencies TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE character_relationships TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE family_trees TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE family_tree_members TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE chapters TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE chapter_links TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE panels TO authenticated;

-- REALTIME PUBLICATION
-- Every table with a postgres_changes subscriber (useChapters, useEvents,
-- useLayers, useStatuses, usePanels). chapters, events, layers and statuses
-- were added ad hoc via the dashboard/SQL editor and are recorded here after
-- the fact; panels was the first tracked here from the start.
ALTER PUBLICATION supabase_realtime ADD TABLE chapters;
ALTER PUBLICATION supabase_realtime ADD TABLE events;
ALTER PUBLICATION supabase_realtime ADD TABLE layers;
ALTER PUBLICATION supabase_realtime ADD TABLE statuses;
ALTER PUBLICATION supabase_realtime ADD TABLE panels;

-- Under the default replica identity a DELETE only writes the primary key to
-- the WAL, so `old` carries no chapter_id and usePanels' filter
-- (chapter_id=eq.…) can never match — remote deletes were silently never
-- delivered. FULL logs the whole old row so the filter matches and the
-- payload is usable. chapters, events, layers and statuses were set to FULL
-- via the SQL editor before this file tracked it (confirmed live:
-- relreplident = 'f'); all five realtime tables are recorded here now.
ALTER TABLE chapters REPLICA IDENTITY FULL;
ALTER TABLE events REPLICA IDENTITY FULL;
ALTER TABLE layers REPLICA IDENTITY FULL;
ALTER TABLE statuses REPLICA IDENTITY FULL;
ALTER TABLE panels REPLICA IDENTITY FULL;

-- RATE LIMITS
-- Supabase Auth limits sign-ins, sign-ups and emails itself, but the Data
-- API has no per-user limit: any signed-in user can call an RPC directly
-- with their token. So the expensive operations take a slot here first:
-- duplicate_project calls it inside the function (a limit in the server
-- action alone wouldn't cover a direct RPC call), and the story bible and
-- outline exports call it through .rpc() before building. The limits are
-- fixed in take_rate_limit, not passed in, so a caller can't set its own.
-- Calling it directly only uses up the caller's own slots.
CREATE TABLE rate_limit_hits (
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  action  TEXT NOT NULL,
  hit_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_rate_limit_hits ON rate_limit_hits (user_id, action, hit_at);
-- RLS on with no policies, no grants and not in the realtime publication:
-- only take_rate_limit (SECURITY DEFINER) reads or writes it.
ALTER TABLE rate_limit_hits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE rate_limit_hits FROM PUBLIC, anon, authenticated;

-- Takes one slot of p_action for the calling user, or returns false when
-- they've used them all in the window. Old hits are cleared as it goes, so
-- the table only ever holds each user's current window.
CREATE OR REPLACE FUNCTION take_rate_limit(p_action TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_user   UUID := auth.uid();
  v_max    INT;
  v_window INTERVAL;
  v_count  INT;
BEGIN
  IF v_user IS NULL THEN RETURN FALSE; END IF;
  CASE p_action
    WHEN 'duplicate_project' THEN v_max := 10; v_window := INTERVAL '1 hour';
    WHEN 'export'            THEN v_max := 10; v_window := INTERVAL '10 minutes';
    ELSE RAISE EXCEPTION 'Unknown rate-limited action: %', p_action;
  END CASE;
  -- One at a time per user and action, so parallel calls can't all pass
  -- the count before any of them records its hit.
  PERFORM pg_advisory_xact_lock(hashtext(v_user::text || ':' || p_action));
  DELETE FROM rate_limit_hits WHERE user_id = v_user AND action = p_action AND hit_at < NOW() - v_window;
  SELECT count(*) INTO v_count FROM rate_limit_hits WHERE user_id = v_user AND action = p_action;
  IF v_count >= v_max THEN RETURN FALSE; END IF;
  INSERT INTO rate_limit_hits (user_id, action) VALUES (v_user, p_action);
  RETURN TRUE;
END;
$$;

-- DUPLICATE PROJECT
-- Single-transaction deep clone: builds an old-id -> new-id temp table per
-- entity type, then inserts every dependent/junction table joined against
-- those maps. p_mode = 'full' clones everything; 'structure' clones only
-- layers/statuses/chapters (+ chapter_links, since chapter-to-chapter
-- continuation is structural, not content) as a blank-content template.
-- layer_groups is intentionally never cloned — confirmed unused app-wide
-- (no code creates rows there), so cloned layers just get group_id = NULL.
CREATE OR REPLACE FUNCTION duplicate_project(
  p_source_project_id UUID,
  p_new_title TEXT,
  p_mode TEXT
) RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_new_project_id UUID;
BEGIN
  IF NOT owns_project(p_source_project_id) THEN
    RAISE EXCEPTION 'Not authorized to duplicate this project';
  END IF;

  IF p_mode NOT IN ('full', 'structure') THEN
    RAISE EXCEPTION 'Invalid mode: %', p_mode;
  END IF;

  -- After the checks, so a refused or malformed call doesn't use a slot.
  -- actions/projects.ts turns 'rate_limited' into a friendly message.
  IF NOT take_rate_limit('duplicate_project') THEN
    RAISE EXCEPTION 'rate_limited';
  END IF;

  -- 1. PROJECT
  INSERT INTO projects (owner_id, folder_id, title, description, cover_image_url, mode, settings, timeline_start, timeline_end, archived)
  SELECT owner_id, folder_id, p_new_title, description, cover_image_url, mode, settings, timeline_start, timeline_end, FALSE
  FROM projects WHERE id = p_source_project_id
  RETURNING id INTO v_new_project_id;

  -- on_project_created_seed_statuses just fired and seeded 5 default
  -- statuses onto v_new_project_id. Undo that before cloning the source
  -- project's real statuses below, otherwise the cloned default collides
  -- with the trigger-seeded one on idx_statuses_one_default_per_project.
  DELETE FROM statuses WHERE project_id = v_new_project_id;

  -- 2. LAYERS
  CREATE TEMP TABLE layer_map ON COMMIT DROP AS
    SELECT id AS old_id, gen_random_uuid() AS new_id
    FROM layers WHERE project_id = p_source_project_id;

  INSERT INTO layers (id, project_id, group_id, name, type, color, position, visible, locked, metadata)
  SELECT m.new_id, v_new_project_id, NULL, l.name, l.type, l.color, l.position, l.visible, l.locked, l.metadata
  FROM layers l JOIN layer_map m ON m.old_id = l.id;

  -- 3. STATUSES
  CREATE TEMP TABLE status_map ON COMMIT DROP AS
    SELECT id AS old_id, gen_random_uuid() AS new_id
    FROM statuses WHERE project_id = p_source_project_id;

  INSERT INTO statuses (id, project_id, name, color, is_default, position)
  SELECT m.new_id, v_new_project_id, s.name, s.color, s.is_default, s.position
  FROM statuses s JOIN status_map m ON m.old_id = s.id;

  -- 4. CHAPTERS (visible is structural, like position, so it's copied in
  -- both modes — a chapter hidden in the source stays hidden in the copy)
  CREATE TEMP TABLE chapter_map ON COMMIT DROP AS
    SELECT id AS old_id, gen_random_uuid() AS new_id
    FROM chapters WHERE project_id = p_source_project_id;

  INSERT INTO chapters (id, project_id, title, position, visible)
  SELECT m.new_id, v_new_project_id, c.title, c.position, c.visible
  FROM chapters c JOIN chapter_map m ON m.old_id = c.id;

  -- 5. CHAPTER LINKS
  INSERT INTO chapter_links (project_id, chapter_id, continues_from_chapter_id)
  SELECT v_new_project_id, cm1.new_id, cm2.new_id
  FROM chapter_links cl
  JOIN chapter_map cm1 ON cm1.old_id = cl.chapter_id
  JOIN chapter_map cm2 ON cm2.old_id = cl.continues_from_chapter_id
  WHERE cl.project_id = p_source_project_id;

  IF p_mode = 'full' THEN
    -- 6. CHARACTERS
    CREATE TEMP TABLE character_map ON COMMIT DROP AS
      SELECT id AS old_id, gen_random_uuid() AS new_id
      FROM characters WHERE project_id = p_source_project_id;

    INSERT INTO characters (id, project_id, name, role, description, color, avatar_url, notes, custom_fields)
    SELECT m.new_id, v_new_project_id, c.name, c.role, c.description, c.color, c.avatar_url, c.notes, c.custom_fields
    FROM characters c JOIN character_map m ON m.old_id = c.id;

    -- Chapters are always cloned (even in 'structure' mode) as a bare
    -- title/position skeleton in step 4. description is real content, and
    -- pov_character_id references characters, which only exist in 'full'
    -- mode — copying either into the unconditional step-4 insert would leak
    -- content into a structure-only template, or worse, leave structure-mode
    -- duplicates with a dangling FK into the SOURCE project's characters.
    -- Backfilled here instead, only for full-mode duplicates, now that
    -- character_map exists. The LEFT JOIN preserves a NULL pov_character_id
    -- rather than dropping the row or erroring.
    UPDATE chapters
    SET description = src.description,
        pov_character_id = chm.new_id
    FROM chapters src
    JOIN chapter_map cm ON cm.old_id = src.id
    LEFT JOIN character_map chm ON chm.old_id = src.pov_character_id
    WHERE chapters.id = cm.new_id AND src.project_id = p_source_project_id;

    -- 7. PLACES
    CREATE TEMP TABLE place_map ON COMMIT DROP AS
      SELECT id AS old_id, gen_random_uuid() AS new_id
      FROM places WHERE project_id = p_source_project_id;

    INSERT INTO places (id, project_id, name, type, color, description, notes, image_url)
    SELECT m.new_id, v_new_project_id, p.name, p.type, p.color, p.description, p.notes, p.image_url
    FROM places p JOIN place_map m ON m.old_id = p.id;

    -- 8. EVENTS (chapter_id is nullable, hence the LEFT JOIN — every other
    -- map join is required, matching each column's NOT NULL constraint)
    CREATE TEMP TABLE event_map ON COMMIT DROP AS
      SELECT id AS old_id, gen_random_uuid() AS new_id
      FROM events WHERE project_id = p_source_project_id;

    INSERT INTO events (
      id, project_id, layer_id, chapter_id, title, description, notes,
      start_date, end_date, position, duration, color, icon, status_id,
      tension_level, word_count, custom_fields, attachments
    )
    SELECT
      em.new_id, v_new_project_id, lm.new_id, cm.new_id,
      e.title, e.description, e.notes, e.start_date, e.end_date, e.position,
      e.duration, e.color, e.icon, sm.new_id, e.tension_level, e.word_count,
      e.custom_fields, e.attachments
    FROM events e
    JOIN event_map em ON em.old_id = e.id
    JOIN layer_map lm ON lm.old_id = e.layer_id
    LEFT JOIN chapter_map cm ON cm.old_id = e.chapter_id
    JOIN status_map sm ON sm.old_id = e.status_id;

    -- 9. EVENT <-> CHARACTER / PLACE
    INSERT INTO event_characters (event_id, character_id, role)
    SELECT em.new_id, chm.new_id, ec.role
    FROM event_characters ec
    JOIN event_map em ON em.old_id = ec.event_id
    JOIN character_map chm ON chm.old_id = ec.character_id;

    INSERT INTO event_places (event_id, place_id)
    SELECT em.new_id, plm.new_id
    FROM event_places ep
    JOIN event_map em ON em.old_id = ep.event_id
    JOIN place_map plm ON plm.old_id = ep.place_id;

    -- 10. EVENT DEPENDENCIES
    INSERT INTO event_dependencies (project_id, source_id, target_id, label, style, color)
    SELECT v_new_project_id, em1.new_id, em2.new_id, ed.label, ed.style, ed.color
    FROM event_dependencies ed
    JOIN event_map em1 ON em1.old_id = ed.source_id
    JOIN event_map em2 ON em2.old_id = ed.target_id
    WHERE ed.project_id = p_source_project_id;

    -- 11. CHARACTER RELATIONSHIPS
    INSERT INTO character_relationships (project_id, source_character_id, target_character_id, relationship_type, relationship_label)
    SELECT v_new_project_id, cm1.new_id, cm2.new_id, cr.relationship_type, cr.relationship_label
    FROM character_relationships cr
    JOIN character_map cm1 ON cm1.old_id = cr.source_character_id
    JOIN character_map cm2 ON cm2.old_id = cr.target_character_id
    WHERE cr.project_id = p_source_project_id;

    -- 12. FAMILY TREES + MEMBERS
    CREATE TEMP TABLE tree_map ON COMMIT DROP AS
      SELECT id AS old_id, gen_random_uuid() AS new_id
      FROM family_trees WHERE project_id = p_source_project_id;

    INSERT INTO family_trees (id, project_id, name, position)
    SELECT m.new_id, v_new_project_id, ft.name, ft.position
    FROM family_trees ft JOIN tree_map m ON m.old_id = ft.id;

    INSERT INTO family_tree_members (tree_id, character_id, x, y)
    SELECT tm.new_id, chm.new_id, ftm.x, ftm.y
    FROM family_tree_members ftm
    JOIN tree_map tm ON tm.old_id = ftm.tree_id
    JOIN character_map chm ON chm.old_id = ftm.character_id;

    -- 13. OUTLINES (content copied verbatim, no remapping needed)
    INSERT INTO outlines (project_id, name, position, content)
    SELECT v_new_project_id, o.name, o.position, o.content
    FROM outlines o
    WHERE o.project_id = p_source_project_id;

    -- 14. PANELS — into each panel's copied chapter, keeping position and
    -- caption; new ids from the column default. image_url is copied as-is:
    -- SQL can't copy Storage objects, so duplicateProject copies each file to
    -- panels/{new project}/{new chapter}/{new panel}/… and repoints it.
    INSERT INTO panels (project_id, chapter_id, position, caption, image_url)
    SELECT v_new_project_id, cm.new_id, pa.position, pa.caption, pa.image_url
    FROM panels pa
    JOIN chapter_map cm ON cm.old_id = pa.chapter_id
    WHERE pa.project_id = p_source_project_id;
  END IF;

  RETURN v_new_project_id;
END;
$$;

-- Trigram indexes power fast ILIKE '%term%' substring search (pg_trgm's
-- main use case — GIN trigram indexes accelerate pattern-match queries that
-- a plain btree index can't help with at all).
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE INDEX IF NOT EXISTS idx_characters_name_trgm ON characters USING GIN (name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_events_title_trgm    ON events USING GIN (title gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_places_name_trgm     ON places USING GIN (name gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_chapters_title_trgm  ON chapters USING GIN (title gin_trgm_ops);

-- SEARCH ENTITIES
-- SECURITY INVOKER (the default, stated explicitly to contrast with
-- duplicate_project's SECURITY DEFINER): runs as the calling user, so
-- characters_select/events_select/places_select's existing owns_project(...)
-- RLS policies apply automatically — no hand-rolled authorization check.
-- p_project_id is nullable: NULL searches across every project the calling
-- user owns (RLS still scopes that to their own rows), a specific UUID
-- scopes to just that project. Either way RLS is what actually enforces
-- ownership — p_project_id only changes what the function expresses, not
-- who's allowed to see what.
-- v1 scope: titles/names only (characters.name, events.title, places.name,
-- chapters.title). No tags (column's empty everywhere, no UI sets it yet),
-- no character_relationships (not independently searchable right now).
-- search_path includes `extensions` because Supabase installs pg_trgm
-- there by default, not `public` — similarity() wouldn't resolve otherwise.
-- Joins to projects for project_id/project_title so the all-projects search
-- UI can label each result with its parent project — RLS on projects
-- (SECURITY INVOKER, same as everything else here) already scopes that join
-- to projects the calling user owns, same as the entity tables themselves.
CREATE OR REPLACE FUNCTION search_entities(p_query TEXT, p_project_id UUID DEFAULT NULL)
RETURNS TABLE (
  entity_type TEXT,
  id UUID,
  title TEXT,
  rank REAL,
  project_id UUID,
  project_title TEXT
)
LANGUAGE sql SECURITY INVOKER SET search_path = public, extensions AS $$
  -- The query is cut at 200 characters (LIMITS.search in lib/validation.ts),
  -- as the app already does, so a direct call can't send a longer one.
  SELECT 'character', c.id, c.name, similarity(c.name, left(p_query, 200)) AS rank, c.project_id, p.title
  FROM characters c JOIN projects p ON p.id = c.project_id
  WHERE (p_project_id IS NULL OR c.project_id = p_project_id)
    AND c.name ILIKE '%' || left(p_query, 200) || '%'

  UNION ALL

  SELECT 'event', e.id, e.title, similarity(e.title, left(p_query, 200)) AS rank, e.project_id, p.title
  FROM events e JOIN projects p ON p.id = e.project_id
  WHERE (p_project_id IS NULL OR e.project_id = p_project_id)
    AND e.title ILIKE '%' || left(p_query, 200) || '%'

  UNION ALL

  SELECT 'place', pl.id, pl.name, similarity(pl.name, left(p_query, 200)) AS rank, pl.project_id, p.title
  FROM places pl JOIN projects p ON p.id = pl.project_id
  WHERE (p_project_id IS NULL OR pl.project_id = p_project_id)
    AND pl.name ILIKE '%' || left(p_query, 200) || '%'

  UNION ALL

  SELECT 'chapter', ch.id, ch.title, similarity(ch.title, left(p_query, 200)) AS rank, ch.project_id, p.title
  FROM chapters ch JOIN projects p ON p.id = ch.project_id
  WHERE (p_project_id IS NULL OR ch.project_id = p_project_id)
    AND ch.title ILIKE '%' || left(p_query, 200) || '%'

  ORDER BY rank DESC
  LIMIT 50;
$$;

-- FUNCTION EXECUTE GRANTS
-- Postgres grants EXECUTE to PUBLIC on every new function, and Supabase's
-- default privileges may also add direct grants to anon and authenticated
-- (in this project's live check they didn't, but revoke both to be safe).
-- Every new function in public needs its grants set explicitly here.
-- Trigger-only functions: EXECUTE is checked at CREATE TRIGGER, not when the
-- trigger fires, so revoking it doesn't stop the triggers.
REVOKE EXECUTE ON FUNCTION handle_new_user()       FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION seed_default_statuses() FROM PUBLIC, anon, authenticated;

-- owns_project is called by every RLS policy; duplicate_project is called
-- via .rpc() in actions/projects.ts. Both stay executable by authenticated.
REVOKE EXECUTE ON FUNCTION owns_project(uuid)                  FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION duplicate_project(uuid, text, text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION owns_project(uuid)                  TO authenticated;
GRANT  EXECUTE ON FUNCTION duplicate_project(uuid, text, text) TO authenticated;

-- search_entities is SECURITY INVOKER, so anon would only ever get empty
-- results through RLS, but like the others it's for signed-in users only
-- (useSearch calls it via .rpc()).
REVOKE EXECUTE ON FUNCTION search_entities(text, uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION search_entities(text, uuid) TO authenticated;

-- take_rate_limit is called by duplicate_project and, through .rpc(), by the
-- export actions; it needs a signed-in caller (auth.uid()).
REVOKE EXECUTE ON FUNCTION take_rate_limit(text) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION take_rate_limit(text) TO authenticated;

-- STORAGE POLICIES
-- The private 'attachments' bucket itself was created in the Supabase
-- dashboard; its limits and its policies on storage.objects are recorded
-- here. It holds images only (covers, place and outline images, storyboard
-- panels and sketches), at most 10 MB each, matching the app's own check
-- (lib/imageTypes.ts). Uploads get random file names (<uuid>.<ext>), so no
-- user-chosen file name ends up in a path.
UPDATE storage.buckets
SET file_size_limit = 10485760,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/gif', 'image/webp']
WHERE id = 'attachments';

-- Every path is <folder>/<project_id>/... (projects/, places/, outlines/,
-- panels/, and chapters/, which nothing uploads to any more but chapter
-- deletes still clean up), so access is scoped to projects the caller owns.
-- Finished exports have their own bucket, below. The
-- project id is compared as text, so a malformed path just doesn't match
-- (storage.foldername returns NULL for a missing segment) rather than making
-- a ::uuid cast throw.
-- Deliberately no UPDATE policy: nothing in the app overwrites (upsert) or
-- moves objects, so those stay denied. duplicateProject does copy files into
-- the new project (storage copy), which needs only SELECT on the source and
-- INSERT on the destination, both in projects the caller owns.
-- Files can only be read or deleted while their project row still exists, so
-- any future project-delete cleanup must remove the files *before* deleting
-- the project. Afterwards they're unreachable through the app.
-- Signed URLs bypass these policies entirely: Storage checks the URL's own
-- token, so existing signed URLs keep working until they expire. Creating a
-- new one (createSignedUrl) does go through the SELECT policy.
CREATE POLICY "Project owners can read attachments"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'attachments'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY "Project owners can upload attachments"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'attachments'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY "Project owners can delete attachments"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'attachments'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );

-- EXPORTS BUCKET
-- Finished story bibles and manuscripts, kept only until the browser has
-- downloaded them (lib/storage/exports). Private, and limited to PDF and DOCX
-- at 50 MB (the free plan's maximum; Storage → Settings' global limit must be
-- at least that), so the attachments bucket can be limited to images. Created
-- here rather than in the dashboard so this file records it. The export
-- actions write as the signed-in user, so these policies mirror the
-- attachments ones, on the same exports/<project_id>/<file> layout; still no
-- UPDATE policy.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('exports', 'exports', false, 52428800,
  ARRAY['application/pdf', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document']);

CREATE POLICY "Project owners can read exports"
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'exports'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY "Project owners can upload exports"
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'exports'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );

CREATE POLICY "Project owners can delete exports"
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'exports'
    AND EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id::text = (storage.foldername(objects.name))[2]
        AND p.owner_id = (SELECT auth.uid())
    )
  );
