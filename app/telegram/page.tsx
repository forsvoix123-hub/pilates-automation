import { Login } from "@/components/login";
import { Studio } from "@/components/studio";
import { StudioDataProvider } from "@/components/studio-data";
import { studioSession } from "@/lib/supabase/server";

export default async function Page({ searchParams }: { searchParams: Promise<{ tab?: string }> }) {
  const { tab } = await searchParams;
  const initialTab = tab === "schedule" || tab === "account" ? tab : "catalog";
  const session = await studioSession();
  if (session.error) {
    return <main className="frame content"><p role="alert">{session.error}</p></main>;
  }
  if (!session.userId) return <Login admin={false} failedLogout={false} telegramTab={initialTab} />;
  return <StudioDataProvider><Studio initialTab={initialTab} inTelegram /></StudioDataProvider>;
}
