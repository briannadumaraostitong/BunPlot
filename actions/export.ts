'use server'

import { createClient } from '@/lib/supabase/server'
import { takeRateLimit } from '@/lib/rateLimit'
import { tiptapToBlocks } from '@/lib/export/outlineIR'
import { renderOutlinesToDocx, type OutlineSection } from '@/lib/export/outlineToDocx'
import { layoutFor, renderOutlinesToPdf } from '@/lib/export/outlineToPdf'
import type { BookDetails } from '@/lib/export/manuscriptLayout'
import { DEFAULT_MANUSCRIPT_OPTIONS, type ManuscriptOptions } from '@/lib/export/manuscriptOptions'
import { COVER_SIZE, PLACE_COVER_SIZE, prepareImage } from '@/lib/export/prepareImage'
import { prepareBlockImages } from '@/lib/export/prepareBlockImages'
import { ENTRY_INDENT } from '@/lib/export/printTypography'
import { buildStoryBible, STORY_BIBLE_SECTIONS, type StoryBibleSection } from '@/lib/export/storyBible'
import { renderStoryBibleToDocx } from '@/lib/export/storyBibleToDocx'
import { renderStoryBibleToPdf } from '@/lib/export/storyBibleToPdf'
import { DOWNLOAD_CONCURRENCY, forEachWithConcurrency } from '@/lib/export/concurrency'
import { EXPORTS_BUCKET, isExportPath, storeExport } from '@/lib/storage/exports'
import { z } from 'zod'
import { id as idSchema, idList, parse } from '@/lib/validation'
import type {
  Chapter,
  Character,
  CharacterRelationship,
  Event,
  FamilyTree,
  FamilyTreeMember,
  Layer,
  Outline,
  Panel,
  Place,
  Status,
} from '@/types/database'

// A finished export, stored for the browser to download (lib/storage/exports;
// lib/export/fetchExport downloads it and discards the stored copy). notice:
// something left out of an otherwise good export (a Book cover, or a story
// bible's place covers, that couldn't be used), to tell the user.
export interface ExportFile {
  url: string
  path: string
  mimeType: string
  filename: string
  notice?: string
}

export type ExportOutlinesResult = ExportFile | { error: string }

const exportFormat = z.enum(['docx', 'pdf'], 'Choose PDF or Word.')

const manuscriptOptions = z.strictObject({
  style: z.enum(['standard', 'book'], 'Choose a style.'),
  pageSize: z.enum(['a4', '6x9'], 'Choose a page size.'),
  includeCover: z.boolean(),
})

const storyBibleSections = z.array(z.enum(STORY_BIBLE_SECTIONS, 'Choose what to include.')).max(STORY_BIBLE_SECTIONS.length)

const COVER_NOTICE = "Couldn't include the cover image, so the book starts at its title page."

// Signed cover URLs only need to outlive the export itself.
const EXPORT_SIGNED_URL_TTL = 60 * 5

const MIME_TYPE = {
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  pdf: 'application/pdf',
} as const

// The signed-in writer's name for a title page: their profile's display name,
// else username, else null.
async function profileAuthor(supabase: Awaited<ReturnType<typeof createClient>>): Promise<string | null> {
  const { data: auth } = await supabase.auth.getUser()
  if (!auth.user) return null
  const { data: profile } = await supabase
    .from('profiles')
    .select('display_name, username')
    .eq('id', auth.user.id)
    .single()
  const p = profile as { display_name: string | null; username: string | null } | null
  return p?.display_name?.trim() || p?.username?.trim() || null
}

// Stores a rendered export for download and describes it for the dialog.
async function deliver(
  supabase: Awaited<ReturnType<typeof createClient>>,
  projectId: string,
  buffer: Buffer,
  format: 'docx' | 'pdf',
  filename: string,
  notice: string | null
): Promise<ExportOutlinesResult> {
  const stored = await storeExport(supabase, projectId, buffer, MIME_TYPE[format], format)
  if ('error' in stored) return stored
  return { ...stored, mimeType: MIME_TYPE[format], filename, ...(notice ? { notice } : {}) }
}

// The Book style's title page: the project's title and cover, and the
// author's name (profileAuthor). A cover that can't be used is left out, with
// a notice.
async function bookDetails(
  supabase: Awaited<ReturnType<typeof createClient>>,
  projectId: string,
  includeCover: boolean
): Promise<{ details: BookDetails; notice: string | null } | { error: string }> {
  const { data: project, error } = await supabase
    .from('projects')
    .select('title, cover_image_url')
    .eq('id', projectId)
    .single()
  if (error || !project) return { error: error?.message ?? 'Project not found' }
  const { title, cover_image_url } = project as { title: string; cover_image_url: string | null }
  const author = await profileAuthor(supabase)

  let coverUrl: string | null = null
  let notice: string | null = null
  if (includeCover && cover_image_url) {
    const { data } = await supabase.storage.from('attachments').createSignedUrl(cover_image_url, EXPORT_SIGNED_URL_TTL)
    const cover = data?.signedUrl
      ? await prepareImage(data.signedUrl, COVER_SIZE)
      : { error: "Couldn't sign the cover's URL." }
    if ('url' in cover) {
      coverUrl = cover.url
    } else {
      console.error('Book cover left out:', cover.error)
      notice = COVER_NOTICE
    }
  }

  return { details: { projectTitle: title, author, coverUrl }, notice }
}

// The story bible's place covers, cropped to 16:9 for print (prepareImage),
// by place id. A cover that can't be used is left out, and the notice names
// the place (or counts them).
async function placeCovers(
  supabase: Awaited<ReturnType<typeof createClient>>,
  places: Place[]
): Promise<{ covers: Map<string, string>; notice: string | null }> {
  const covers = new Map<string, string>()
  const withCover = places.filter((p): p is Place & { image_url: string } => p.image_url !== null)
  if (withCover.length === 0) return { covers, notice: null }

  // One batch call for every cover, as getStoryboardPanels does.
  const { data } = await supabase.storage
    .from('attachments')
    .createSignedUrls([...new Set(withCover.map((p) => p.image_url))], EXPORT_SIGNED_URL_TTL)
  const urlByPath = new Map(
    (data ?? []).flatMap((entry) => (entry.path && entry.signedUrl ? [[entry.path, entry.signedUrl] as const] : []))
  )

  const failed: string[] = []
  await forEachWithConcurrency(withCover, DOWNLOAD_CONCURRENCY, async (p) => {
    const url = urlByPath.get(p.image_url)
    const cover = url ? await prepareImage(url, PLACE_COVER_SIZE) : { error: "Couldn't sign the cover's URL." }
    if ('url' in cover) {
      covers.set(p.id, cover.url)
    } else {
      console.error(`Place cover left out (${p.id}):`, cover.error)
      failed.push(p.name)
    }
  })

  const notice =
    failed.length === 0
      ? null
      : failed.length === 1
        ? `Couldn't include the cover image for ${failed[0]}, so its card has none.`
        : `Couldn't include the cover images for ${failed.length} places, so their cards have none.`
  return { covers, notice }
}

// The finished file goes through Storage (deliver), since covers and images
// can make it bigger than a function's response may be.
// options: the style and page size, for either format.
export async function exportOutlines(
  projectId: string,
  outlineIds: string[],
  format: 'docx' | 'pdf',
  options: ManuscriptOptions = DEFAULT_MANUSCRIPT_OPTIONS
): Promise<ExportOutlinesResult> {
  const parsed = parse(z.tuple([idSchema, idList, exportFormat, manuscriptOptions]), [
    projectId,
    outlineIds,
    format,
    options,
  ])
  if ('error' in parsed) return parsed
  ;[projectId, outlineIds, format, options] = parsed.data
  if (outlineIds.length === 0) return { error: 'No documents selected' }

  const supabase = await createClient()
  // Before any of the work (previews count: each is a full build).
  const limited = await takeRateLimit(supabase, 'export')
  if (limited) return { error: limited }

  const { data, error } = await supabase
    .from('outlines')
    .select('*')
    .eq('project_id', projectId)
    .in('id', outlineIds)
    .order('position')

  if (error) return { error: error.message }
  const outlines = (data ?? []) as Outline[]
  if (outlines.length === 0) return { error: 'No documents found' }

  // Images scaled down for print, no wider than this layout's text.
  const documents = await prepareBlockImages(
    outlines.map((o) => tiptapToBlocks(o.content)),
    layoutFor(options.style, options.pageSize).textWidth
  )
  const sections: OutlineSection[] = outlines.map((o, i) => ({ title: o.name, blocks: documents[i] }))

  let book: BookDetails | undefined
  let notice: string | null = null
  if (options.style === 'book') {
    const result = await bookDetails(supabase, projectId, options.includeCover)
    if ('error' in result) return result
    book = result.details
    notice = result.notice
  }

  let buffer: Buffer
  try {
    const render = format === 'docx' ? renderOutlinesToDocx : renderOutlinesToPdf
    buffer = await render(sections, { style: options.style, pageSize: options.pageSize, book })
  } catch (err) {
    console.error('Outline export error:', err)
    return { error: 'Failed to generate export' }
  }
  const filename = `${outlines.length === 1 ? outlines[0].name : 'Outline Export'}.${format}`
  return deliver(supabase, projectId, buffer, format, filename, notice)
}

// Delivered through Storage as exportOutlines is. Always exports the whole
// project, regardless of any filters active on the Timeline tab.
export async function exportStoryBible(
  projectId: string,
  sections: StoryBibleSection[],
  format: 'docx' | 'pdf'
): Promise<ExportOutlinesResult> {
  const parsed = parse(z.tuple([idSchema, storyBibleSections, exportFormat]), [projectId, sections, format])
  if ('error' in parsed) return parsed
  ;[projectId, sections, format] = parsed.data

  const selected = new Set(sections.filter((s) => STORY_BIBLE_SECTIONS.includes(s)))
  if (selected.size === 0) return { error: 'No sections selected' }

  const supabase = await createClient()
  // Before any of the work (previews count: each is a full build).
  const limited = await takeRateLimit(supabase, 'export')
  if (limited) return { error: limited }

  const [
    author,
    projectRes,
    charactersRes,
    relationshipsRes,
    treesRes,
    treeMembersRes,
    placesRes,
    chaptersRes,
    eventsRes,
    layersRes,
    statusesRes,
    eventCharactersRes,
    eventPlacesRes,
  ] = await Promise.all([
    profileAuthor(supabase),
    supabase.from('projects').select('title, description').eq('id', projectId).single(),
    supabase.from('characters').select('*').eq('project_id', projectId),
    supabase.from('character_relationships').select('*').eq('project_id', projectId),
    supabase.from('family_trees').select('*').eq('project_id', projectId),
    supabase
      .from('family_tree_members')
      .select('tree_id, character_id, x, y, created_at, family_trees!inner(project_id)')
      .eq('family_trees.project_id', projectId),
    supabase.from('places').select('*').eq('project_id', projectId),
    supabase.from('chapters').select('*').eq('project_id', projectId),
    supabase.from('events').select('*').eq('project_id', projectId),
    supabase.from('layers').select('*').eq('project_id', projectId),
    supabase.from('statuses').select('*').eq('project_id', projectId),
    supabase
      .from('event_characters')
      .select('event_id, character_id, events!inner(project_id)')
      .eq('events.project_id', projectId),
    supabase
      .from('event_places')
      .select('event_id, place_id, events!inner(project_id)')
      .eq('events.project_id', projectId),
  ])

  const failed = [
    projectRes, charactersRes, relationshipsRes, treesRes, treeMembersRes, placesRes,
    chaptersRes, eventsRes, layersRes, statusesRes, eventCharactersRes, eventPlacesRes,
  ].find((res) => res.error)
  if (failed?.error) return { error: failed.error.message }

  const project = projectRes.data as { title: string; description: string | null } | null
  const projectTitle = project?.title ?? 'Untitled'
  const places = (placesRes.data ?? []) as Place[]
  const { covers, notice } = selected.has('places')
    ? await placeCovers(supabase, places)
    : { covers: new Map<string, string>(), notice: null }

  const built = buildStoryBible({
    projectTitle,
    projectDescription: project?.description ?? null,
    author,
    sections: selected,
    characters: (charactersRes.data ?? []) as Character[],
    relationships: (relationshipsRes.data ?? []) as CharacterRelationship[],
    familyTrees: (treesRes.data ?? []) as FamilyTree[],
    familyTreeMembers: (treeMembersRes.data ?? []) as FamilyTreeMember[],
    places,
    placeCovers: covers,
    chapters: (chaptersRes.data ?? []) as Chapter[],
    events: (eventsRes.data ?? []) as Event[],
    layers: (layersRes.data ?? []) as Layer[],
    statuses: (statusesRes.data ?? []) as Status[],
    eventCharacters: (eventCharactersRes.data ?? []) as { event_id: string; character_id: string }[],
    eventPlaces: (eventPlacesRes.data ?? []) as { event_id: string; place_id: string }[],
  })
  // Images in place descriptions and notes scaled down for print, no wider
  // than a card's text on the story bible's A4 page.
  let bible = built
  if (built.places) {
    const documents = await prepareBlockImages(
      built.places.flatMap((p) => [p.description, p.notes]),
      // Laid out indented to the place's name (storyBibleToPdf, storyBibleToDocx).
      layoutFor('standard', 'a4').textWidth - ENTRY_INDENT
    )
    bible = {
      ...built,
      places: built.places.map((p, i) => ({ ...p, description: documents[2 * i], notes: documents[2 * i + 1] })),
    }
  }

  let buffer: Buffer
  try {
    buffer = format === 'docx' ? await renderStoryBibleToDocx(bible) : await renderStoryBibleToPdf(bible)
  } catch (err) {
    console.error('Story bible export error:', err)
    return { error: 'Failed to generate export' }
  }
  return deliver(supabase, projectId, buffer, format, `${projectTitle} - Story Bible.${format}`, notice)
}

// Deletes an export's stored copy once the browser has it (fetchExport).
// Only ever one of this project's exports.
export async function discardExport(projectId: string, path: string) {
  const parsed = parse(z.tuple([idSchema, z.string('Not an export')]), [projectId, path])
  if ('error' in parsed) return parsed
  ;[projectId, path] = parsed.data
  if (!isExportPath(projectId, path)) return { error: 'Not an export' }
  const supabase = await createClient()
  const { error } = await supabase.storage.from(EXPORTS_BUCKET).remove([path])
  if (error) return { error: error.message }
  return { success: true }
}

// Long enough for a big export to download every image from the browser;
// the URLs are only ever handed to that one export run.
const STORYBOARD_SIGNED_URL_TTL = 60 * 60 // 1h

export interface StoryboardPanel {
  id: string
  number: number
  caption: string | null
  // Both null for a panel with no image — kept so the PDF can still show its
  // caption in an empty frame; the ZIP skips it. url alone is null if signing
  // failed, which both exports treat as a failed download.
  path: string | null
  url: string | null
}

export interface StoryboardChapter {
  id: string
  title: string
  panels: StoryboardPanel[]
}

// projectDescription and author (profileAuthor): for the PDF's cover, as on
// the story bible's, when there are any.
export type StoryboardResult =
  | { projectTitle: string; projectDescription: string | null; author: string | null; chapters: StoryboardChapter[] }
  | { error: string }

// Data only — both files are built in the browser (lib/export/storyboardZip.ts
// and storyboardToPdf.tsx), which fetch each image straight from Storage. Routing the image bytes
// back through this action would hit Vercel's 4.5 MB response cap on any
// storyboard with more than a handful of panels.
export async function getStoryboardPanels(projectId: string, chapterIds: string[]): Promise<StoryboardResult> {
  const parsed = parse(z.tuple([idSchema, idList]), [projectId, chapterIds])
  if ('error' in parsed) return parsed
  ;[projectId, chapterIds] = parsed.data
  if (chapterIds.length === 0) return { error: 'No chapters selected' }

  const supabase = await createClient()
  const [author, projectRes, chaptersRes, panelsRes] = await Promise.all([
    profileAuthor(supabase),
    supabase.from('projects').select('title, description').eq('id', projectId).single(),
    supabase
      .from('chapters')
      .select('id, title, position')
      .eq('project_id', projectId)
      .in('id', chapterIds)
      .order('position'),
    supabase
      .from('panels')
      .select('id, chapter_id, position, image_url, caption')
      .eq('project_id', projectId)
      .in('chapter_id', chapterIds)
      .order('position'),
  ])

  const failed = [projectRes, chaptersRes, panelsRes].find((res) => res.error)
  if (failed?.error) return { error: failed.error.message }

  const chapters = (chaptersRes.data ?? []) as Pick<Chapter, 'id' | 'title' | 'position'>[]
  const panels = (panelsRes.data ?? []) as Pick<Panel, 'id' | 'chapter_id' | 'position' | 'image_url' | 'caption'>[]

  // One batch call for every image, same as withPanelCoverUrls in actions/panels.ts.
  const paths = panels.map((p) => p.image_url).filter((path): path is string => path !== null)
  let urlByPath = new Map<string, string>()
  if (paths.length > 0) {
    const { data, error } = await supabase.storage
      .from('attachments')
      .createSignedUrls(paths, STORYBOARD_SIGNED_URL_TTL)
    if (error) return { error: error.message }
    urlByPath = new Map(
      (data ?? []).flatMap((entry) => (entry.path && entry.signedUrl ? [[entry.path, entry.signedUrl] as const] : []))
    )
  }

  const project = projectRes.data as { title: string; description: string | null } | null
  return {
    projectTitle: project?.title ?? 'Untitled',
    projectDescription: project?.description?.trim() || null,
    author,
    chapters: chapters.map((ch) => ({
      id: ch.id,
      title: ch.title,
      // Numbered across every panel in the chapter, imageless ones included,
      // so "Panel n" and the file order match the Panels tab even when the
      // ZIP skips panels that have no image.
      panels: panels
        .filter((p) => p.chapter_id === ch.id)
        .map((p, i) => ({
          id: p.id,
          number: i + 1,
          caption: p.caption,
          path: p.image_url,
          url: p.image_url ? (urlByPath.get(p.image_url) ?? null) : null,
        })),
    })),
  }
}
