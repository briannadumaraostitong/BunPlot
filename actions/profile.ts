'use server'

import { createClient } from '@/lib/supabase/server'
import { revalidatePath } from 'next/cache'
import { z } from 'zod'
import { LIMITS, parse, trimmedText } from '@/lib/validation'

interface UpdateProfileInput {
  display_name?: string
  sound_enabled?: boolean
  sound_volume?: number
}

// The display name may be cleared, as the Settings form allows.
const profileUpdate = z.strictObject({
  display_name: trimmedText('Display name', LIMITS.displayName).optional(),
  sound_enabled: z.boolean().optional(),
  sound_volume: z.int('Volume must be a whole number.').min(0, 'Volume must be between 0 and 100.').max(100, 'Volume must be between 0 and 100.').optional(),
})

export async function updateProfile(
  input: UpdateProfileInput
): Promise<{ error: string } | { success: true }> {
  const parsed = parse(profileUpdate, input)
  if ('error' in parsed) return parsed

  const supabase = await createClient()

  const { data: { user }, error: authError } = await supabase.auth.getUser()

  if (authError || !user) {
    return { error: 'Not authenticated — please sign in again' }
  }

  const { error } = await supabase
    .from('profiles')
    .update(parsed.data as never)
    .eq('id', user.id)

  if (error) {
    console.error('Profile update error:', error)
    return { error: error.message }
  }

  revalidatePath('/settings')
  return { success: true }
}
