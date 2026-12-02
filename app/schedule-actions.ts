"use server";

import { studioSession } from "@/lib/supabase/server";
import { studioTimestamp } from "@/lib/supabase/schedule-time";
import type { Slot } from "@/lib/demo";

export type ScheduleTemplate = {
  id: string; service_id: string; trainer_id: string; weekdays: number[]; local_time: string;
  starts_on: string; ends_on: string | null; active: boolean;
};
export type SchedulePreview = {
  local_date: string; starts_at: string | null; status: "ready" | "existing" | "invalid_time" | "assignment" | "overlap";
  class_id: string | null; revision: string; kind: Slot["kind"] | null; capacity: number | null;
  duration_minutes: number; price_amount: number | null; currency: string; free_cancellation_hours: number;
};
export type ClassEdit = { saved?: true; revision?: string; affected?: { id: string; name: string; status: "pending" | "confirmed" }[] };

function scheduleError(error: { code?: string }) {
  switch (error.code) {
    case "23P01": return "У этого тренера уже есть занятие в выбранное время.";
    case "HF002": return "Новая дата не покрывается абонементом одного из участников. Проверьте резерв.";
    case "HF016": return "Новая дата попадает в заморозку абонемента участника.";
    case "HF020": return "У занятия есть история записей. Изменять услугу или формат нельзя.";
    case "HF030": return "Проверьте активность шаблона, настройки услуги и назначение тренера.";
    case "HF031": return "Расписание или условия изменились. Обновите предварительный просмотр.";
    case "HF032": return "Перенос начавшегося занятия или занятия с итогом посещения недоступен.";
    case "42501": return "Действие доступно администратору.";
    case "PGRST202": return "Примените миграцию повторяющегося расписания.";
    case "22023":
    case "23514": return "Проверьте назначение тренера, даты, время и количество мест.";
    default: return "Не удалось сохранить или загрузить расписание.";
  }
}

export async function listScheduleTemplates() {
  const { db, userId } = await studioSession();
  if (!db || !userId) return { error: "Войдите в CRM." };
  const { data, error } = await db.rpc("list_schedule_templates");
  return error ? { error: scheduleError(error) } : { templates: data as ScheduleTemplate[] };
}

export async function saveScheduleTemplate(template: Omit<ScheduleTemplate, "id"> & { id?: string }) {
  const { db, userId } = await studioSession();
  if (!db || !userId) return { error: "Войдите в CRM." };
  const { data, error } = await db.rpc("save_schedule_template", {
    p_id: template.id ?? null, p_service: template.service_id, p_trainer: template.trainer_id,
    p_weekdays: template.weekdays, p_time: template.local_time, p_starts: template.starts_on,
    p_ends: template.ends_on, p_active: template.active,
  });
  return error ? { error: scheduleError(error) } : { id: data as string };
}

export async function previewScheduleTemplate(id: string, from: string, weeks: number) {
  const { db, userId } = await studioSession();
  if (!db || !userId) return { error: "Войдите в CRM." };
  const { data, error } = await db.rpc("preview_schedule_template", { p_id: id, p_from: from, p_weeks: weeks });
  return error ? { error: scheduleError(error) } : { slots: data as SchedulePreview[] };
}

export async function generateScheduleTemplate(id: string, from: string, weeks: number, selection: Record<string, string>) {
  const { db, userId } = await studioSession();
  if (!db || !userId) return { error: "Войдите в CRM." };
  const { data, error } = await db.rpc("generate_schedule_template", {
    p_id: id, p_from: from, p_weeks: weeks, p_selection: selection,
  });
  return error ? { error: scheduleError(error) } : { created: data as number };
}

export async function saveClassEdit(slot: Slot, acknowledgement?: string) {
  const { db, userId } = await studioSession();
  if (!db || !userId) return { error: "Войдите в CRM." };
  const starts = studioTimestamp(slot.date, slot.time);
  if (!starts || !slot.employeeId || !Number.isSafeInteger(slot.capacity) || slot.capacity < 1) {
    return { error: "Проверьте дату, время, сотрудника и количество мест." };
  }
  const { data, error } = await db.rpc("edit_studio_class", {
    p_id: slot.id, p_service: slot.service, p_trainer: slot.employeeId, p_starts: starts,
    p_kind: slot.kind, p_capacity: slot.capacity, p_acknowledgement: acknowledgement ?? null,
  });
  return error ? { error: scheduleError(error) } : { result: data as ClassEdit };
}
