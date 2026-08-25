// Fill these in with your Supabase project's values (Project Settings → API).
// The anon key is safe to expose in client code — it only grants what RLS
// and the SECURITY DEFINER functions allow (see db/02_rls.sql).
const SUPABASE_URL = "https://iwzbsxlkcptcvmzomngl.supabase.co";
const SUPABASE_ANON_KEY = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Iml3emJzeGxrY3B0Y3Ztem9tbmdsIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODc1OTU0NzksImV4cCI6MjEwMzE3MTQ3OX0.uPS7xAmys_vYhzO8ZmAdJyT3wfIikHHS_Amz4EZqugU";

const supabaseClient = window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON_KEY);
