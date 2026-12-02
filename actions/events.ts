'use server'

import { createClient } from '@/lib/supabase/server'
import { revalidatePath } from 'next/cache'
import { z } from 'zod'
import {
  finite,
  hexColor,
  id as idSchema,
  idList,
  LIMITS,
  name as nameSchema,
  parse,
  text,
  withSuffix,
} from '@/lib/validation'

interface CreateEventInput {
  project_id: string
  layer_id: string
  chapter_id?: string | null
  title: string
  position?: number
  duration?: number
}

const eventTitle = nameSchema('Event title')

const eventCreate = z.strictObject({
  project_id: idSchema,
  layer_id: idSchema,
  chapter_id: idSchema.nullable().optional(),
  title: eventTitle,
  position: finite.optional(),
  duration: finite.optional(),
})

// What the event dialog saves. Description and notes are rich text (HTML),
// kept exactly as written.
const eventUpdate = z.object({
  id: idSchema,
  projectId: idSchema,
  updates: z.strictObject({
    title: eventTitle.optional(),
    description: text('Description', LIMITS.html).optional(),
    notes: text('Notes', LIMITS.html).optional(),
    status_id: idSchema.optional(),
    layer_id: idSchema.optional(),
    chapter_id: idSchema.nullable().optional(),
    color: hexColor.optional(),
  }),
})

export async function createEvent(input: CreateEventInput) {
  const parsed = parse(eventCreate, input)
  if ('error' in parsed) return parsed
  input = parsed.data

  const supabase = await createClient()

  // status_id has no DB default (unlike the deprecated status column), so
  // every new event needs one resolved explicitly or every status-pill
  // lookup added in this migration would find nothing for it.
  const { data: defaultStatusRow } = await supabase
    .from('statuses')
    .select('id')
    .eq('project_id', input.project_id)
    .eq('is_default', true)
    .single()

  const defaultStatus = defaultStatusRow as { id: string } | null

  const { data, error } = await supabase
    .from('events')
    .insert({
      ...input,
      status_id: defaultStatus?.id,
      position: input.position ?? 0,
      duration: input.duration ?? 0.05,
    } as never)
    .select()
    .single()

  if (error) return { error: error.message }
  revalidatePath(`/projects/${input.project_id}`)
  return data
}

export async function updateEvent(
  id: string,
  projectId: string,
  updates: Partial<{
    title: string
    description: string
    notes: string
    color: string
    status_id: string
    layer_id: string
    chapter_id: string | null
  }>
) {
  const parsed = parse(eventUpdate, { id, projectId, updates })
  if ('error' in parsed) return parsed
  ;({ id, projectId, updates } = parsed.data)

  const supabase = await createClient()
  const { error } = await supabase
    .from('events')
    .update(updates as never)
    .eq('id', id)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

export async function deleteEvent(id: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema]), [id, projectId])
  if ('error' in parsed) return parsed
  ;[id, projectId] = parsed.data

  const supabase = await createClient()
  const { error } = await supabase
    .from('events')
    .delete()
    .eq('id', id)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

export async function reorderEvents(projectId: string, orderedIds: string[]) {
  const parsed = parse(z.tuple([idSchema, idList]), [projectId, orderedIds])
  if ('error' in parsed) return parsed
  ;[projectId, orderedIds] = parsed.data

  const supabase = await createClient()
  const results = await Promise.all(
    orderedIds.map((id, index) =>
      supabase
        .from('events')
        .update({ position: index } as never)
        .eq('id', id)
    )
  )
  revalidatePath(`/projects/${projectId}`)
  // Each row is its own update; report the first failure instead of
  // claiming the whole order saved.
  const failed = results.find((r) => r.error)
  if (failed?.error) return { error: failed.error.message }
  return { success: true }
}

export async function moveEventToChapter(
  id: string,
  projectId: string,
  chapterId: string,
  layerId?: string
) {
  const parsed = parse(z.tuple([idSchema, idSchema, idSchema, idSchema.optional()]), [id, projectId, chapterId, layerId])
  if ('error' in parsed) return parsed
  ;[id, projectId, chapterId, layerId] = parsed.data

  const supabase = await createClient()
  const updates: Record<string, unknown> = { chapter_id: chapterId }
  if (layerId) updates.layer_id = layerId

  const { error } = await supabase
    .from('events')
    .update(updates as never)
    .eq('id', id)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

export async function duplicateEvent(eventId: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema]), [eventId, projectId])
  if ('error' in parsed) return parsed
  ;[eventId, projectId] = parsed.data

  const supabase = await createClient()

  const { data: original, error: fetchError } = await supabase
    .from('events')
    .select('*')
    .eq('id', eventId)
    .single()

  if (fetchError || !original) return { error: 'Event not found' }

  const orig = original as {
    layer_id: string
    chapter_id: string | null
    title: string
    description: string | null
    notes: string | null
    status_id: string | null
    color: string | null
    position: number
    duration: number
  }

  // The copy goes directly after the original: halfway to the next event in
  // the same cell (position is a FLOAT), or one past the original if it's
  // last. Reusing orig.position would tie with the original.
  let nextInCell = supabase
    .from('events')
    .select('position')
    .eq('layer_id', orig.layer_id)
    .gt('position', orig.position)
    .order('position', { ascending: true })
    .limit(1)
  nextInCell = orig.chapter_id ? nextInCell.eq('chapter_id', orig.chapter_id) : nextInCell.is('chapter_id', null)
  const { data: nextRows } = await nextInCell
  const next = (nextRows ?? [])[0] as { position: number } | undefined
  const copyPosition = next ? (orig.position + next.position) / 2 : orig.position + 1

  const { data, error } = await supabase
    .from('events')
    .insert({
      project_id: projectId,
      layer_id: orig.layer_id,
      chapter_id: orig.chapter_id,
      // Shortened if need be, so the copy's title stays within the limit.
      title: withSuffix(orig.title, ' (Copy)', LIMITS.name),
      description: orig.description,
      notes: orig.notes,
      status_id: orig.status_id,
      color: orig.color,
      position: copyPosition,
      duration: orig.duration,
    } as never)
    .select()
    .single()

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return data
}