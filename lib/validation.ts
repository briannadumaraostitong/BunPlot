import { z } from 'zod'
import { IMAGE_EXTENSIONS } from '@/lib/imageTypes'
import { THEME_SETTINGS, type ThemeSetting } from '@/lib/themes'
import type { AppMode, LayerType, PlaceType, RelationshipType } from '@/types/database'

// Input checks for the server actions. Server actions are public endpoints:
// whatever a caller posts arrives as their arguments, whatever the TypeScript
// types say. Each action parses its input with these schemas and returns
// { error } with a sentence to show when it doesn't fit. The database's
// CHECK constraints hold the same limits for writes that don't come through
// an action (supabase/schema.sql), so keep the two in step.

// The limits, in characters unless named as bytes.
export const LIMITS = {
  name: 200,
  folderName: 100,
  statusName: 50,
  displayName: 80,
  role: 100,
  relationshipLabel: 100,
  caption: 500,
  projectDescription: 2_000,
  // Rich text stored as HTML (event and character descriptions and notes):
  // the markup counts too, so it's roomy.
  html: 200_000,
  // Tiptap documents stored as JSON, measured as UTF-8 bytes.
  placeDocBytes: 200 * 1024,
  // Under the 1 MB a server action's request may carry, so a large outline
  // gets this message rather than Next's own error.
  outlineDocBytes: 900 * 1024,
  ids: 500,
  coordinate: 100_000,
  // A number, not characters: the highest birth order (1 = oldest).
  birthOrder: 999,
  search: 200,
  email: 254,
  passwordBytes: 72,
} as const

const bytes = (text: string) => new TextEncoder().encode(text).length

// ── Shared pieces ───────────────────────────────────────────

// Any id Postgres stores (8-4-4-4-12 hex), without z.uuid()'s stricter
// version and variant checks.
export const id = z.guid("That item couldn't be found.")

export const idList = z.array(id).max(LIMITS.ids, 'Too many items at once.')

// A name or title: trimmed, then 1 to max characters.
export const name = (label: string, max: number = LIMITS.name) =>
  z
    .string()
    .trim()
    .min(1, `${label} can't be empty.`)
    .max(max, `${label} is too long (max ${max} characters).`)

// Trimmed short text that may be left empty (a display name).
export const trimmedText = (label: string, max: number) =>
  z.string().trim().max(max, `${label} is too long (max ${max} characters).`)

// Text kept exactly as written: descriptions, notes and rich text (HTML) are
// never trimmed.
export const text = (label: string, max: number) =>
  z.string().max(max, `${label} is too long (max ${max.toLocaleString('en-US')} characters).`)

export const hexColor = z.string().regex(/^#[0-9a-f]{6}$/i, 'Choose a color from the picker.')

// z.number() already turns down NaN and Infinity.
export const finite = z.number('Enter a number.')

// A character's place among their siblings: a whole number, 1 (oldest) to
// LIMITS.birthOrder, as characters_birth_order_range holds it.
export const birthOrder = z
  .int('Birth order must be a whole number.')
  .min(1, `Birth order must be between 1 and ${LIMITS.birthOrder}.`)
  .max(LIMITS.birthOrder, `Birth order must be between 1 and ${LIMITS.birthOrder}.`)

// A Tiptap document ({ type: 'doc', … }), or {} for one never edited, no
// larger than maxBytes as stored.
export const tiptapDoc = (label: string, maxBytes: number) => {
  const unreadable = `${label} couldn't be read. Reload the page and try again.`
  return z
    .record(z.string(), z.unknown(), unreadable)
    .refine(
      (doc) =>
        Object.keys(doc).length === 0 ||
        (doc.type === 'doc' && (doc.content === undefined || Array.isArray(doc.content))),
      { error: unreadable, abort: true }
    )
    .refine((doc) => bytes(JSON.stringify(doc)) <= maxBytes, {
      error: `${label} is too large to save (max ${Math.round(maxBytes / 1024)} KB).`,
    })
}

// A storage path made by the upload handlers: the given folders, then a
// random id and an image extension (lib/imageTypes.ts imageFileName).
const UUID_PATTERN = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
export const imagePath = (...folders: string[]) => {
  const prefix = folders.map((f) => f.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('/')
  const pattern = new RegExp(`^${prefix}/${UUID_PATTERN}\\.(${IMAGE_EXTENSIONS.join('|')})$`, 'i')
  return z.string().regex(pattern, "That image couldn't be saved. Upload it again.")
}

// Checks an image path being saved: a new one must match the shape (schema,
// from imagePath); one identical to what's already stored is accepted as it
// is, since older rows can hold paths made before that shape (a duplicate's
// shared cover). readStored runs only when the shape doesn't match.
export async function checkImagePath(
  path: string,
  schema: z.ZodType<string>,
  readStored: () => Promise<string | null | undefined>
): Promise<Invalid | null> {
  const checked = parse(schema, path)
  if (!('error' in checked)) return null
  return (await readStored()) === path ? null : checked
}

// Shortens text to fit max characters once suffix is added, cutting whole
// characters (never half an emoji), as for "<title> (Copy)".
export function withSuffix(text: string, suffix: string, max: number): string {
  const chars = Array.from(text)
  while (chars.length > 0 && chars.join('').length + suffix.length > max) chars.pop()
  return chars.join('').trimEnd() + suffix
}

// ── Accounts ────────────────────────────────────────────────

// An email address, trimmed, matched as browsers match type="email" fields
// (the forms' inputs already require it), so no address that works today is
// turned down.
export const email = z
  .string()
  .trim()
  .min(1, 'Enter your email address.')
  .max(LIMITS.email, `Email is too long (max ${LIMITS.email} characters).`)
  .pipe(z.email({ pattern: z.regexes.html5Email, error: 'Enter a valid email address.' }))

// An email link's token_hash (lib/emailLinks.ts). Seen on a real reset link
// (2026-11-24): "pkce_" and 56 hex characters. Kept to that alphabet rather
// than that exact shape, so other link types and future formats still work.
export const emailLinkToken = z.string('That link is incomplete.').regex(/^[A-Za-z0-9_-]{1,200}$/, 'That link is incomplete.')

// A theme setting to save: System ('sync') or one of the themes
// (lib/themes.ts THEME_SETTINGS, so a new theme is allowed as soon as it's
// added). Removed themes are mapped when read (normalizeThemeSetting), so
// they're never saved.
export const themeSetting = z.enum(THEME_SETTINGS as [ThemeSetting, ...ThemeSetting[]], 'Choose a theme.')

// ── Enums ───────────────────────────────────────────────────

// From a record with every value of the type as a key, so adding or dropping
// one in types/database.ts (which mirrors the Postgres enums) fails the build
// until this list matches.
function enumOf<T extends string>(values: Record<T, true>, message: string) {
  return z.enum(Object.keys(values) as [T, ...T[]], message)
}

export const appMode = enumOf<AppMode>({ basic: true, advanced: true }, 'Choose a mode.')

export const layerType = enumOf<LayerType>(
  { main: true, character: true, subplot: true, theme: true, custom: true },
  'Choose a layer type.'
)

export const relationshipType = enumOf<RelationshipType>(
  { parent: true, sibling: true, spouse: true, friend: true, enemy: true, mentor: true, rival: true, other: true },
  'Choose a relationship type.'
)

export const placeType = enumOf<PlaceType>(
  {
    city: true,
    town: true,
    village: true,
    building: true,
    room: true,
    country: true,
    region: true,
    world: true,
    other: true,
  },
  'Choose a place type.'
)

// ── Parsing ─────────────────────────────────────────────────

// invalid: the error is one of these messages, written to be shown as it is
// (reportResult in lib/notify.ts puts it in the toast), unlike a database
// error's raw text.
export type Invalid = { error: string; invalid: true }

// A message of this kind made by hand, for a check outside a schema.
export const invalid = (error: string): Invalid => ({ error, invalid: true })

// The parsed (trimmed) value, or { error, invalid } with the first problem's
// message, ready for an action to return as it is.
export function parse<S extends z.ZodType>(schema: S, input: unknown): { data: z.output<S> } | Invalid {
  const result = schema.safeParse(input)
  if (result.success) return { data: result.data }
  const issue = result.error.issues[0]
  // Unknown fields in an update come from code, not from the writer.
  if (issue?.code === 'unrecognized_keys') {
    return { error: "That change couldn't be saved. Reload the page and try again.", invalid: true }
  }
  return { error: issue?.message ?? "That change couldn't be saved.", invalid: true }
}
