import { bookingOccupiesSeat, formatDate, slotBookingPolicy, type Booking, type Direction, type Locale, type StudioSchedule, type Employee, type Service, type Slot } from "@/lib/demo";

type MembershipPeriod = { direction: Direction; startsOn: string | null; expiresOn: string | null };
export type MembershipPlanTerms = {
  name: string; price_rsd: number; total_sessions: number; validity_days: number;
  freeze_days: number; service_ids: string[];
};
export type MembershipPlan = MembershipPlanTerms & { id: string; active: boolean };
export type MembershipFreeze = { id: string; starts_on: string; ends_on: string; resumed_on: string | null };
export type ClientAccess = {
  client_id: string;
  status: "not_invited" | "invited" | "activated" | "expired" | "revoked";
  expires_at: string | null;
};
export type Membership = {
  id: string; client: string; name: string; total: number; remaining: number; reserved: number;
  direction: Direction | null; startsOn: string | null; expiresOn: string | null;
  planTerms: MembershipPlanTerms | null;
  autoActivation: boolean;
  freezeDaysUsed: number;
  freezes: MembershipFreeze[];
};
const bookingMembershipLabels = {
  ru: { label: "Абонемент", from: "с", until: "до", activation: "ожидает активации", noDates: "даты не заданы", missing: "сведения недоступны" },
  en: { label: "Membership", from: "from", until: "through", activation: "awaiting activation", noDates: "no dates set", missing: "details unavailable" },
  sr: { label: "Članarina", from: "od", until: "do", activation: "čeka aktivaciju", noDates: "datumi nisu podešeni", missing: "podaci nisu dostupni" },
};

export function bookingMembershipText(booking: Booking, memberships: Membership[], locale: Locale) {
  if (!booking.membershipId) return null;
  const labels = bookingMembershipLabels[locale];
  const membership = memberships.find((item) => item.id === booking.membershipId && item.client === booking.client);
  if (!membership) return `${labels.label}: ${labels.missing}`;
  const dates = [
    membership.startsOn && `${labels.from} ${formatDate(membership.startsOn, locale)}`,
    membership.expiresOn && `${labels.until} ${formatDate(membership.expiresOn, locale)}`,
  ].filter(Boolean).join(" ");
  const duplicate = memberships.some((item) => item.id !== membership.id && item.client === membership.client &&
    item.name === membership.name && item.startsOn === membership.startsOn && item.expiresOn === membership.expiresOn);
  return `${labels.label}: ${membership.name} · ${dates || (membership.autoActivation ? labels.activation : labels.noDates)}${duplicate ? ` · #${membership.id.slice(-8)}` : ""}`;
}
export type StudioData = Omit<StudioSchedule, "bookings"> & {
  bookings: (Booking & { id: string })[];
  memberships: Membership[];
  membershipPlans: MembershipPlan[];
  clientAccess?: ClientAccess[];
  telegramStatus?: { client_id: string; linked: boolean }[];
  today: string;
  freeCancellationHours: number;
};

export type StudioCommand =
  | { type: "booking"; slot: string; client?: string; guestNote?: string }
  | { type: "booking-status"; id: string; action: "approve" | "reject" | "attend" | "no-show" | "cancel"; membershipId?: string }
  | { type: "booking-refund"; id: string; reason: string }
  | { type: "pair-settlement"; id: string; decision: "charge" | "waive" }
  | { type: "cancellation-settings"; hours: number }
  | { type: "client"; name: string; email: string }
  | { type: "employee"; employee: Employee; editing: boolean }
  | { type: "employee-status"; id: string; active: boolean }
  | { type: "class"; slot: Slot }
  | { type: "class-status"; id: string; cancelled: boolean }
  | { type: "service"; service: Service; editing: boolean }
  | { type: "service-status"; id: string; active: boolean }
  | ({ type: "new-membership"; client: string; name: string; total: number } & MembershipPeriod)
  | { type: "issue-membership-from-plan"; client: string; planId: string; direction: Direction }
  | { type: "membership-plan"; id?: string; terms: MembershipPlanTerms; active: boolean }
  | { type: "freeze-membership"; id: string; startsOn: string; endsOn: string }
  | { type: "end-membership-freeze"; id: string; freezeId: string }
  | ({ type: "membership"; id: string; remaining: number } & MembershipPeriod);

export function membershipStatus(item: Membership, date: string) {
  if (!item.direction) return "unconfigured";
  if (item.autoActivation && !item.startsOn) return "awaitingActivation";
  if (item.startsOn && item.startsOn > date) return "future";
  if (item.expiresOn && item.expiresOn < date) return "expired";
  if (item.freezes?.some((freeze) => freeze.starts_on <= date && date <= freeze.ends_on &&
      (!freeze.resumed_on || date < freeze.resumed_on))) return "frozen";
  return "active";
}

export function matchingMemberships(state: StudioData, client: string, slot: Slot) {
  const direction = state.services.find((service) => service.id === slot.service)?.direction;
  return state.memberships.filter((item) => {
    const status = membershipStatus(item, slot.date);
    return item.client === client && item.direction === direction &&
      (status === "active" || status === "awaitingActivation") &&
      (item.planTerms ? item.planTerms.service_ids.includes(slot.service) : slot.kind === "group");
  });
}

export function bookingMode(state: StudioData, client: string | undefined, slot: Slot) {
  if (!client || slotBookingPolicy(slot) === "manual") return "request";
  const matching = matchingMemberships(state, client, slot);
  if (matching.length === 0) return "request";
  return matching.some((item) => item.remaining > item.reserved) ? "book" : "exhausted";
}

export function bookingForSchedule(state: StudioData, slot: Slot) {
  const attempts = state.bookings.filter((booking) => booking.slot === slot.id);
  const active = attempts.find(bookingOccupiesSeat) ?? (slot.kind === "pair" ? attempts.find((booking) =>
    booking.pairChargePending || (booking.membershipCharged && !booking.refundedAt)) : undefined);
  const previous = attempts[0]?.status;
  return { active, retry: !active && (previous === "rejected" || previous === "cancelled") };
}
