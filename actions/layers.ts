'use server'

import { createClient } from '@/lib/supabase/server'
import { revalidatePath } from 'next/cache'
import { LAYER_COLORS } from '@/lib/theme.config'
import { z } from 'zod'
import { hexColor, id as idSchema, idList, layerType, name as nameSchema, parse } from '@/lib/validation'
import type { LayerType } from '@/types/database'

const layerName = nameSchema('Layer name')
// Every type but main: a project's one main layer is made with the project
// (createProject) and can't be deleted, so another is never added.
const newLayerType = layerType.exclude(['main'], 'Choose a layer type.')

const layerUpdate = z.strictObject({
  name: layerName.optional(),
  color: hexColor.optional(),
  visible: z.boolean().optional(),
  locked: z.boolean().optional(),
})

export async function createLayer(
  projectId: string,
  name: string,
  type: LayerType = 'custom'
) {
  const parsed = parse(z.tuple([idSchema, layerName, newLayerType]), [projectId, name, type])
  if ('error' in parsed) return parsed
  ;[projectId, name, type] = parsed.data

  const supabase = await createClient()

  const { data: existing } = await supabase
    .from('layers')
    .select('position')
    .eq('project_id', projectId)
    .order('position', { ascending: false })
    .limit(1)

  const existingLayer = existing?.[0] as { position: number } | undefined
  const nextPosition = (existingLayer?.position ?? -1) + 1
  const color = LAYER_COLORS[nextPosition % LAYER_COLORS.length]

  const { data, error } = await supabase
    .from('layers')
    .insert({
      project_id: projectId,
      name,
      type,
      color,
      position: nextPosition,
    } as never)
    .select()
    .single()

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return data
}

export async function updateLayer(
  id: string,
  projectId: string,
  updates: {
    name?: string
    color?: string
    visible?: boolean
    locked?: boolean
  }
) {
  const parsed = parse(z.tuple([idSchema, idSchema, layerUpdate]), [id, projectId, updates])
  if ('error' in parsed) return parsed
  ;[id, projectId, updates] = parsed.data

  const supabase = await createClient()
  const { error } = await supabase
    .from('layers')
    .update(updates as never)
    .eq('id', id)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}

export async function reorderLayers(projectId: string, orderedIds: string[]) {
  const parsed = parse(z.tuple([idSchema, idList]), [projectId, orderedIds])
  if ('error' in parsed) return parsed
  ;[projectId, orderedIds] = parsed.data

  const supabase = await createClient()
  const results = await Promise.all(
    orderedIds.map((id, index) =>
      supabase
        .from('layers')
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

export async function deleteLayer(id: string, projectId: string) {
  const parsed = parse(z.tuple([idSchema, idSchema]), [id, projectId])
  if ('error' in parsed) return parsed
  ;[id, projectId] = parsed.data

  const supabase = await createClient()
  const { error } = await supabase
    .from('layers')
    .delete()
    .eq('id', id)

  if (error) return { error: error.message }
  revalidatePath(`/projects/${projectId}`)
  return { success: true }
}