'use server'

import { createClient } from '@/lib/supabase/server'
import { revalidatePath } from 'next/cache'
import { LAYER_COLORS } from '@/lib/theme.config'
import { listFilesRecursive, removeInBatches } from '@/lib/storage/attachments'
import { z } from 'zod'
import {
  checkImagePath,
  hexColor,
  id as idSchema,
  imagePath,
  LIMITS,
  name as nameSchema,
  parse,
  placeType,
  tiptapDoc,
} from '@/lib/validation'
import type { Place, PlaceType } from '@/types/database'

const placeName = nameSchema('Place name')

const placeUpdate = z.strictObject({
  name: placeName.optional(),
  type: placeType.optional(),
  color: hexColor.optional(),
  description: tiptapDoc('The description', LIMITS.placeDocBytes).optional(),
  notes: tiptapDoc('The notes', LIMITS.placeDocBytes).optional(),
  // The path's shape is checked in updatePlace, against this place's folder.
  image_url: z.string().nullable().optional(),
})

// Cover images live in the private 'attachments' bucket (same bucket Outline
// uses for embedded body images), so reads need a signed URL. Recomputed on
// every getPlaces() call, so a short TTL is fine — unlike Outline's body
// images, which bake a 10-year signed URL directly into saved content because
// that content isn't refetched on every load.
const COVER_SIGNED_URL_TTL = 60 * 60 * 24 // 24h

export interface PlaceWithCover extends Place {
  cover_url: string | null
}

async function withCoverUrls(
  supabase: Awaited<ReturnType<typeof createClient>>,
  places: Place[]
): Promise<PlaceWithCover[]> {
  return Promise.all(
    places.map(async (place) => {
      if (!place.image_url) return { ...place, cover_url: null }
      const { data } = await supabase.storage
        .from('attachments')
        .createSignedUrl(place.image_url, COVER_SIGNED_URL_TTL)
      return { ...place, cover_url: data?.signedUrl ?? null }
    })
  )
}

// ── Places ──────────────────────────────────────────────────

export async function getPlaces(projectId: string): Promise<{ error: string } | PlaceWithCover[]> {
  const supabase = await createClient()
  const { data, error } = await supabase
    .from('places')
    .select('*')
    .eq('project_id', projectId)
    .order('created_at', { ascending: true })

  if (error) return { error: error.message }
  return withCoverUrls(supabase, (data ?? []) as Place[])
}

export async function createPlace(projectId: string, name: string) {
  const parsed = parse(z.tuple([idSchema, placeName]), [projectId, name])
  if ('error' in parsed) return parsed
  ;[projectId, name] = parsed.data

  const supabase = await createClient()

  const { count } = await supabase
    .from('places')
    .select('id', { count: 'exact', head: true })
    .eq('project_id', projectId)

  const color = LAYER_COLORS[(count ?? 0) % LAYER_COLORS.length]

  const { data, error } = await supabase
    .from('places')
    .insert({ project_id: projectId, name, color } as never)
    .select()
    .single()

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { ...(data as Place), cover_url: null }
}

export async function updatePlace(
  id: string,
  projectId: string,
  updates: Partial<{
    name: string
    type: PlaceType
    color: string
    description: Record<string, unknown>
    notes: Record<string, unknown>
    image_url: string | null
  }>
) {
  const parsed = parse(z.tuple([idSchema, idSchema, placeUpdate]), [id, projectId, updates])
  if ('error' in parsed) return parsed
  ;[id, projectId, updates] = parsed.data

  const supabase = await createClient()

  // A new cover is one the upload handler made in this place's folder; the
  // stored path, resent unchanged, is accepted whatever its shape.
  const cover = updates.image_url
  if (cover) {
    const problem = await checkImagePath(cover, imagePath('places', projectId, id), async () => {
      const { data } = await supabase.from('places').select('image_url').eq('id', id).maybeSingle()
      return (data as { image_url: string | null } | null)?.image_url
    })
    if (problem) return problem
  }

  const { error } = await supabase.from('places').update(updates as never).eq('id', id)
  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

// Removes a deleted place's folder: its cover plus any images left from when
// description/notes allowed them. Same contract as deleteChapter's cleanup —
// after the row is gone, Storage errors logged, never returned. Files another
// place still points at are kept: projects duplicated before covers were
// copied (see duplicateProject) share the original's cover file, so deleting
// the original place mustn't break the copy's cover.
async function removePlaceFiles(
  supabase: Awaited<ReturnType<typeof createClient>>,
  projectId: string,
  placeId: string
) {
  const prefix = `places/${projectId}/${placeId}`
  let paths: string[]
  try {
    paths = await listFilesRecursive(supabase, prefix)
  } catch (err) {
    console.error('Place file listing error:', prefix, err)
    return
  }
  if (paths.length === 0) return

  const { data: stillUsed, error } = await supabase
    .from('places')
    .select('image_url')
    .in('image_url', paths)
  if (error) {
    // Can't tell what's still in use, so keep everything rather than risk
    // deleting another place's cover.
    console.error('Place file reference check error:', error)
    return
  }
  const keep = new Set(((stillUsed ?? []) as { image_url: string }[]).map((r) => r.image_url))
  await removeInBatches(supabase, paths.filter((p) => !keep.has(p)), 'Place')
}

export async function deletePlace(id: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema]), [id, projectId])
  if ('error' in parsed) return parsed
  ;[id, projectId] = parsed.data

  const supabase = await createClient()
  // project_id from the row actually deleted, as in deleteChapter: the
  // cleanup can't be pointed at the wrong folder, and nothing is touched if
  // RLS deleted nothing.
  const { data: deletedRows, error } = await supabase
    .from('places')
    .delete()
    .eq('id', id)
    .select('project_id')
  if (error) return { error: error.message }

  const deleted = (deletedRows ?? [])[0] as { project_id: string } | undefined
  if (deleted) {
    try {
      await removePlaceFiles(supabase, deleted.project_id, id)
    } catch (err) {
      console.error('Place file cleanup error:', err)
    }
  }

  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

// ── Event <-> Place links ───────────────────────────────────

export interface EventPlaceLink {
  event_id: string
  place_id: string
}

export async function getEventPlaceLinks(
  projectId: string
): Promise<{ error: string } | EventPlaceLink[]> {
  const supabase = await createClient()
  const { data, error } = await supabase
    .from('event_places')
    .select('event_id, place_id, events!inner(project_id)')
    .eq('events.project_id', projectId)

  if (error) return { error: error.message }

  return ((data ?? []) as { event_id: string; place_id: string }[]).map((row) => ({
    event_id: row.event_id,
    place_id: row.place_id,
  }))
}

export async function getPlacesForEvent(eventId: string): Promise<{ error: string } | Place[]> {
  const supabase = await createClient()
  const { data, error } = await supabase
    .from('event_places')
    .select('places(*)')
    .eq('event_id', eventId)

  if (error) return { error: error.message }

  return ((data ?? []) as { places: Place | null }[])
    .map((row) => row.places)
    .filter((place): place is Place => place !== null)
}

export async function linkEventToPlace(eventId: string, placeId: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema, idSchema]), [eventId, placeId, projectId])
  if ('error' in parsed) return parsed
  ;[eventId, placeId, projectId] = parsed.data

  const supabase = await createClient()
  const { error } = await supabase
    .from('event_places')
    .insert({ event_id: eventId, place_id: placeId } as never)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

export async function unlinkEventFromPlace(eventId: string, placeId: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema, idSchema]), [eventId, placeId, projectId])
  if ('error' in parsed) return parsed
  ;[eventId, placeId, projectId] = parsed.data

  const supabase = await createClient()
  const { error } = await supabase
    .from('event_places')
    .delete()
    .eq('event_id', eventId)
    .eq('place_id', placeId)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}
