import { AccountAccess } from "@/components/account-access";

export const metadata = { robots: { index: false, follow: false }, referrer: "no-referrer" } as const;

export default function Page() {
  return <AccountAccess recovery />;
}
