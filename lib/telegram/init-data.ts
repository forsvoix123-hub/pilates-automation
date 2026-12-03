import { createHmac, timingSafeEqual } from "node:crypto";

export function verifyTelegramInitData(raw: unknown, token: string, now = Math.floor(Date.now() / 1000)) {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > 8192 || !/^\d+:[\w-]+$/.test(token)) return null;
  const fields = new URLSearchParams(raw);
  if (new Set(fields.keys()).size !== fields.size ||
    [...fields].some(([key, value]) => !/^[a-z_]+$/.test(key) || /[\r\n]/.test(value))) return null;
  const hash = fields.get("hash");
  const date = fields.get("auth_date");
  if (!hash || !/^[a-f0-9]{64}$/.test(hash) || !date || !/^\d{1,10}$/.test(date)) return null;
  const issued = Number(date);
  if (issued <= now - 300 || issued > now + 5) return null;
  fields.delete("hash");
  fields.sort();
  const payload = [...fields].map(([key, value]) => `${key}=${value}`).join("\n");
  const key = createHmac("sha256", "WebAppData").update(token).digest();
  const expected = createHmac("sha256", key).update(payload).digest();
  if (!timingSafeEqual(expected, Buffer.from(hash, "hex"))) return null;
  try {
    const user = JSON.parse(fields.get("user") ?? "null") as { id?: unknown } | null;
    if (typeof user?.id !== "number" || !Number.isSafeInteger(user.id) || user.id <= 0 || user.id >= 2 ** 52) return null;
    return { id: String(user.id), issued, fingerprint: hash };
  } catch {
    return null;
  }
}

export function signTelegramLink(userId: string, proof: NonNullable<ReturnType<typeof verifyTelegramInitData>>, key: string) {
  return createHmac("sha256", Buffer.from(key, "hex"))
    .update(`harmony-telegram-link-v1:${userId}:${proof.id}:${proof.issued}:${proof.fingerprint}`)
    .digest("hex");
}
