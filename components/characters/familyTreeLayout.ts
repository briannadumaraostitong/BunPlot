import type { Character, CharacterRelationship } from '@/types/database'

// The family tree canvas's layout and connector math (RelationshipCanvas).
// No React here: positions in, positions and SVG paths out.

export interface Point {
  x: number
  y: number
}

export interface NodeSize {
  width: number
  height: number
}

// Drawn as family-tree connectors rather than as a straight line with a tag.
// A sibling link gets no line of its own when a shared bar already shows it;
// unsharedSiblingLinks lists the ones it can't.
export const FAMILY_TYPES: ReadonlySet<string> = new Set(['parent', 'sibling', 'spouse'])

const MARGIN = 40 // from the canvas's left edge
const TOP_MARGIN = 72 // from the canvas's top, clear of the Arrange button
const SPOUSE_GAP = 48 // between partners' cards
const SIBLING_GAP = 40 // between siblings' blocks
const FAMILY_GAP = 96 // between unrelated families
const ROW_GAP = 88 // from one row's card bottoms to the next row's tops

function addLink(map: Map<string, string[]>, from: string, to: string) {
  const list = map.get(from)
  if (!list) map.set(from, [to])
  else if (!list.includes(to)) list.push(to)
}

// Parent and spouse links between characters on the tree. For 'parent', the
// source is the parent of the target.
function familyGraph(onTree: Set<string>, relationships: CharacterRelationship[]) {
  const parentsOf = new Map<string, string[]>()
  const spousesOf = new Map<string, string[]>()
  for (const rel of relationships) {
    const a = rel.source_character_id
    const b = rel.target_character_id
    if (a === b || !onTree.has(a) || !onTree.has(b)) continue
    if (rel.relationship_type === 'parent') {
      addLink(parentsOf, b, a)
    } else if (rel.relationship_type === 'spouse') {
      addLink(spousesOf, a, b)
      addLink(spousesOf, b, a)
    }
  }
  return { parentsOf, spousesOf }
}

// Sibling links no bar can show: the two share no parent on the tree (or
// have none there). The canvas draws these like its other links, a line
// with a tag, so two siblings side by side don't read as partners.
export function unsharedSiblingLinks(
  memberIds: string[],
  relationships: CharacterRelationship[]
): Set<string> {
  const onTree = new Set(memberIds)
  const { parentsOf } = familyGraph(onTree, relationships)
  const ids = new Set<string>()
  for (const rel of relationships) {
    if (rel.relationship_type !== 'sibling') continue
    const a = rel.source_character_id
    const b = rel.target_character_id
    if (a === b || !onTree.has(a) || !onTree.has(b)) continue
    const parentsOfB = parentsOf.get(b) ?? []
    if (!(parentsOf.get(a) ?? []).some((p) => parentsOfB.includes(p))) ids.add(rel.id)
  }
  return ids
}

const pairKey = (a: string, b: string) => (a < b ? `${a}:${b}` : `${b}:${a}`)

// Partners side by side. With three or more, the one with the most partners
// goes in the middle, so each spouse line runs between neighbours instead of
// behind another card.
function orderPartners(group: string[], spousesOf: Map<string, string[]>) {
  if (group.length < 3) return group
  const partnersIn = (id: string) => (spousesOf.get(id) ?? []).filter((s) => group.includes(s)).length
  const hub = group.reduce((best, id) => (partnersIn(id) > partnersIn(best) ? id : best))
  const rest = group.filter((id) => id !== hub)
  const half = Math.floor(rest.length / 2)
  return [...rest.slice(0, half), hub, ...rest.slice(half)]
}

// Partners in one row, placed together, and the units hanging below them.
interface Unit {
  members: string[]
  row: number
  children: Unit[]
  // The member whose parents this unit hangs below, if any.
  child?: string
}

// Lays the tree out by generation: each child a row below its lowest parent,
// partners side by side in one row, siblings left to right by birth order
// (oldest first), each couple centered over its children. Families with no
// link between them sit side by side. Returns a position for every member.
export function arrangeFamilyTree(
  memberIds: string[],
  characters: Character[],
  relationships: CharacterRelationship[],
  size: NodeSize
): Map<string, Point> {
  const { parentsOf, spousesOf } = familyGraph(new Set(memberIds), relationships)
  const charactersById = new Map(characters.map((c) => [c.id, c]))

  // Birth order, unset ones after; then name, then id so ties never shuffle.
  function compareCharacters(a: string, b: string) {
    const ca = charactersById.get(a)
    const cb = charactersById.get(b)
    const oa = ca?.birth_order ?? Infinity
    const ob = cb?.birth_order ?? Infinity
    if (oa !== ob) return oa < ob ? -1 : 1
    return (ca?.name ?? '').localeCompare(cb?.name ?? '') || a.localeCompare(b)
  }

  // Generations: a child below its lowest parent, partners level with each
  // other. Bounded, so a loop in the data (A parent of B, B parent of A)
  // can't run forever; it only leaves those rows out of order.
  const generation = new Map(memberIds.map((id) => [id, 0]))
  const gen = (id: string) => generation.get(id) ?? 0
  for (let pass = 0; pass <= memberIds.length; pass++) {
    let changed = false
    for (const id of memberIds) {
      let g = gen(id)
      for (const p of parentsOf.get(id) ?? []) g = Math.max(g, gen(p) + 1)
      for (const s of spousesOf.get(id) ?? []) g = Math.max(g, gen(s))
      if (g !== gen(id)) {
        generation.set(id, g)
        changed = true
      }
    }
    if (!changed) break
  }
  // Only the rows in use, top to bottom, so nothing leaves an empty row.
  const rowOf = new Map(
    [...new Set(generation.values())].sort((a, b) => a - b).map((g, i) => [g, i] as const)
  )

  const unitOf = new Map<string, Unit>()
  const units: Unit[] = []
  for (const id of [...memberIds].sort(compareCharacters)) {
    if (unitOf.has(id)) continue
    // Partners in the same row, and their partners in turn.
    const group = [id]
    for (let i = 0; i < group.length; i++) {
      for (const s of spousesOf.get(group[i]) ?? []) {
        if (!group.includes(s) && gen(s) === gen(id)) group.push(s)
      }
    }
    const unit: Unit = { members: orderPartners(group, spousesOf), row: rowOf.get(gen(id)) ?? 0, children: [] }
    units.push(unit)
    for (const m of group) unitOf.set(m, unit)
  }

  // Each unit hangs below one parent unit, which is always in a higher row,
  // so the units form a forest. A couple whose partners both have parents
  // on the tree hangs below the first one's; the other family's line runs
  // across to them.
  const roots: Unit[] = []
  for (const unit of units) {
    let parentUnit: Unit | undefined
    for (const m of unit.members) {
      parentUnit = (parentsOf.get(m) ?? [])
        .map((p) => unitOf.get(p))
        .find((u): u is Unit => u !== undefined && u.row < unit.row)
      if (parentUnit) {
        unit.child = m
        break
      }
    }
    if (parentUnit) parentUnit.children.push(unit)
    else roots.push(unit)
  }
  for (const unit of units) {
    unit.children.sort((a, b) => compareCharacters(a.child!, b.child!))
  }
  roots.sort((a, b) => a.row - b.row || compareCharacters(a.members[0], b.members[0]))

  // Widths: a unit's own cards, and the room its whole branch needs.
  const ownWidth = (u: Unit) => u.members.length * size.width + (u.members.length - 1) * SPOUSE_GAP
  const childrenWidth = new Map<Unit, number>()
  const branchWidth = new Map<Unit, number>()
  function measure(u: Unit): number {
    const kids =
      u.children.reduce((sum, c) => sum + measure(c), 0) + Math.max(0, u.children.length - 1) * SIBLING_GAP
    childrenWidth.set(u, kids)
    const width = Math.max(ownWidth(u), kids)
    branchWidth.set(u, width)
    return width
  }

  const positions = new Map<string, Point>()
  const rowHeight = size.height + ROW_GAP
  // A unit centered at the top of its branch, its children's branches side
  // by side below it, the whole block centered under it.
  function place(u: Unit, left: number) {
    const width = branchWidth.get(u)!
    const y = TOP_MARGIN + u.row * rowHeight
    let x = left + (width - ownWidth(u)) / 2
    for (const m of u.members) {
      positions.set(m, { x: Math.round(x), y })
      x += size.width + SPOUSE_GAP
    }
    let childLeft = left + (width - childrenWidth.get(u)!) / 2
    for (const c of u.children) {
      place(c, childLeft)
      childLeft += branchWidth.get(c)! + SIBLING_GAP
    }
  }

  let left = MARGIN
  for (const root of roots) {
    const width = measure(root)
    place(root, left)
    left += width + FAMILY_GAP
  }
  return positions
}

export interface FamilyConnector {
  key: string
  // An SVG path of straight segments.
  d: string
}

// Family-tree lines from wherever the cards are now, so they follow a drag:
// a spouse line between partners; for each set of parents, one line down
// from the middle of their spouse line (or from each parent's card when
// there's one parent, or they aren't partners) to a bar, then a short drop
// to each child. Members' positions only; links to anyone off the tree
// aren't drawn.
export function familyConnectors(
  positions: Map<string, Point>,
  relationships: CharacterRelationship[],
  size: NodeSize
): FamilyConnector[] {
  const { parentsOf, spousesOf } = familyGraph(new Set(positions.keys()), relationships)
  const connectors: FamilyConnector[] = []
  const spouseMid = new Map<string, Point>()

  for (const [a, partners] of spousesOf) {
    for (const b of partners) {
      if (a > b) continue // each pair once
      const pa = positions.get(a)!
      const pb = positions.get(b)!
      const [l, r] = pa.x <= pb.x ? [pa, pb] : [pb, pa]
      // Facing edges at the cards' middle height; centers when they overlap.
      const apart = r.x >= l.x + size.width
      const x1 = apart ? l.x + size.width : l.x + size.width / 2
      const x2 = apart ? r.x : r.x + size.width / 2
      const y1 = l.y + size.height / 2
      const y2 = r.y + size.height / 2
      spouseMid.set(pairKey(a, b), { x: (x1 + x2) / 2, y: (y1 + y2) / 2 })
      connectors.push({ key: `spouse:${pairKey(a, b)}`, d: `M${x1},${y1} L${x2},${y2}` })
    }
  }

  // Children grouped by their exact set of parents on the tree.
  const families = new Map<string, { parents: string[]; children: string[] }>()
  for (const [child, parents] of parentsOf) {
    const sorted = [...parents].sort()
    const key = sorted.join(':')
    const family = families.get(key)
    if (family) family.children.push(child)
    else families.set(key, { parents: sorted, children: [child] })
  }

  for (const [key, { parents, children }] of families) {
    const parentPoints = parents.map((id) => positions.get(id)!)
    const childPoints = children.map((id) => positions.get(id)!)
    const mid = parents.length === 2 ? spouseMid.get(pairKey(parents[0], parents[1])) : undefined
    const origins = mid
      ? [mid]
      : parentPoints.map((p) => ({ x: p.x + size.width / 2, y: p.y + size.height }))
    // Halfway between the rows; just above the children if a drag has put
    // them level with or above their parents.
    const parentBottom = Math.max(...parentPoints.map((p) => p.y + size.height))
    const childTop = Math.min(...childPoints.map((p) => p.y))
    const barY = childTop > parentBottom ? (parentBottom + childTop) / 2 : childTop - 16
    const childXs = childPoints.map((p) => p.x + size.width / 2)
    const xs = [...origins.map((o) => o.x), ...childXs]
    const segments = [
      ...origins.map((o) => `M${o.x},${o.y} V${barY}`),
      `M${Math.min(...xs)},${barY} H${Math.max(...xs)}`,
      ...childPoints.map((p, i) => `M${childXs[i]},${barY} V${p.y}`),
    ]
    connectors.push({ key: `family:${key}`, d: segments.join(' ') })
  }
  return connectors
}
