import { toast } from 'sonner'

// User-visible error feedback for failed actions. Errors only — optimistic UI
// already shows success. Wording: "Couldn't [verb] [thing].", optionally
// followed by a short retry hint ("Check your connection and try again.").
// Raw Supabase/Postgres text never goes in the toast, only to the console.

interface NotifyOptions {
  // A fixed id makes repeat failures replace one toast instead of stacking —
  // for anything that retries on its own, like autosave ('outline-save').
  id?: string
}

export function notifyError(message: string, detail?: unknown, options?: NotifyOptions) {
  if (detail !== undefined) console.error(message, detail)
  toast.error(message, { id: options?.id })
}

// Removes a deduped error toast once the thing it reported has recovered
// (e.g. the next autosave succeeded).
export function dismissError(id: string) {
  toast.dismiss(id)
}

const REQUEST_FAILED_MESSAGE = "Couldn't reach the server. Check your connection and try again."

// Server actions reject, rather than returning { error }, when the request
// itself fails (offline, server unreachable). Folds that into the same shape
// so reportResult covers both: await settle(updateOutline(...)).
export function settle<T>(promise: Promise<T>): Promise<T | { error: string }> {
  return promise.catch((err: unknown) => {
    console.error('Request failed:', err)
    return { error: REQUEST_FAILED_MESSAGE }
  })
}

// A database CHECK constraint turned a write down (Postgres 23514, whose
// message is always 'violates check constraint "<name>"'). Those are the
// limits in supabase/schema.sql, named <table>_<column>_<rule>; the app's own
// checks are stricter, so only a write that skips them gets here. Returns a
// sentence for the rules that have one, or null for any other error.
function checkViolationMessage(error: unknown): string | null {
  if (typeof error !== 'string') return null
  const name = /violates check constraint "([^"]+)"/.exec(error)?.[1]
  if (!name) return null
  if (name.endsWith('_not_blank')) return "That can't be empty."
  if (/_(length|size)$/.test(name)) return "That's too long to save."
  if (name.endsWith('_range')) return 'That number is out of range.'
  return null
}

// For server-action results shaped { error: string } | T. Toasts on error and
// returns false; otherwise returns true and narrows result to its success
// shape, so call sites stay one line:
//   if (!reportResult(result, "Couldn't delete the place.")) return
// An input check's message (marked invalid by lib/validation.ts parse) is
// shown instead of message, since it says what to change; any other error
// keeps message (or, for a database CHECK limit, a sentence for it), so raw
// database text stays out of the toast.
export function reportResult<T>(
  result: T,
  message: string,
  options?: NotifyOptions
): result is Exclude<T, { error: string }> {
  if (typeof result === 'object' && result !== null && 'error' in result) {
    const { error, invalid } = result as { error: unknown; invalid?: unknown }
    if (invalid === true && typeof error === 'string') {
      // Something the writer typed (too long, empty), not a fault: the toast
      // only, no console.error (which Next's dev overlay reports as an error).
      notifyError(error, undefined, options)
    } else {
      // Still logged, like any database error.
      notifyError(checkViolationMessage(error) ?? message, error, options)
    }
    return false
  }
  return true
}
