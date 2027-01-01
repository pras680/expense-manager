// Where the Supabase URL and anon key come from, in order:
//  1. Runtime: the two <meta name="billskills-..."> tags in index.html. The
//     container image fills them at start-up (docker/prod/40-runtime-config.sh)
//     so the same image runs against any backend without a rebuild.
//  2. Build time: VITE_SUPABASE_URL / VITE_SUPABASE_ANON_KEY (vite dev, and any
//     host that bakes them in at build). The meta tags are empty there.
function runtimeConfig(name: string): string | undefined {
  const value = document.querySelector<HTMLMetaElement>(`meta[name="${name}"]`)?.content.trim()
  return value || undefined
}

const supabaseUrl = runtimeConfig('billskills-supabase-url') ?? import.meta.env.VITE_SUPABASE_URL
const supabaseAnonKey = runtimeConfig('billskills-supabase-anon-key') ?? import.meta.env.VITE_SUPABASE_ANON_KEY

if (!supabaseUrl || !supabaseAnonKey) {
  throw new Error(
    'Missing Supabase config. For local dev, copy .env.example to .env.local and fill in VITE_SUPABASE_URL / VITE_SUPABASE_ANON_KEY. In the container image, set SUPABASE_URL / SUPABASE_ANON_KEY.'
  )
}

export const env = {
  supabaseUrl: supabaseUrl as string,
  supabaseAnonKey: supabaseAnonKey as string
}
