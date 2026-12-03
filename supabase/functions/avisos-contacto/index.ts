type Cursor = { through_at: string; pending_through_at: string | null };
type WeeklySummary = { week_start: string; scheduled_classes: number; pending_classes: number };

const reply = (body: string, status = 200) => new Response(body, { status });
const panelUrl = "https://emilynatacion.com/solicitudes.html#mensajes";

Deno.serve(async (request) => {
  if (request.method !== "POST") return reply("Método no permitido", 405);

  const secret = Deno.env.get("CONTACT_ALERT_JOB_SECRET");
  if (!secret || request.headers.get("Authorization") !== `Bearer ${secret}`) {
    return reply("Sin acceso", 401);
  }

  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const dbUrl = Deno.env.get("SUPABASE_URL");
  const resendKey = Deno.env.get("RESEND_API_KEY");
  const recipient = Deno.env.get("CONTACT_ALERT_TO");
  if (!serviceKey || !dbUrl) {
    return reply("Configuración incompleta", 503);
  }

  // Supabase REST usa la credencial de servidor. La clave nunca sale al navegador.
  async function database<T>(
    table: string, params: Record<string, string>, data?: object, method = data ? "PATCH" : "GET"
  ): Promise<T> {
    const url = new URL(`/rest/v1/${table}`, dbUrl);
    url.search = new URLSearchParams(params).toString();
    const result = await fetch(url, {
      method,
      headers: {
        apikey: serviceKey!,
        Authorization: `Bearer ${serviceKey}`,
        "Content-Type": "application/json",
        Prefer: "return=representation"
      },
      body: data ? JSON.stringify(data) : undefined,
      signal: AbortSignal.timeout(10_000)
    });
    if (!result.ok) throw Error(`Base de datos: ${result.status}`);
    return await result.json();
  }

  // El trabajo privado ya corre todos los días y usa la API para borrar binarios.
  try {
    const objects = await database<{ name: string }[]>("rpc/orphan_order_receipts", {}, {}, "POST");
    if (objects.length) {
      const removed = await fetch(new URL("/storage/v1/object/comprobantes-pago", dbUrl), {
        method: "DELETE",
        headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" },
        body: JSON.stringify({ prefixes: objects.map(({ name }) => name) }),
        signal: AbortSignal.timeout(8000)
      });
      if (!removed.ok) throw Error(`Storage: ${removed.status}`);
    }
  } catch {
    console.error("No se pudieron limpiar los comprobantes vencidos.");
  }
  if (!recipient) return reply("Configuración incompleta", 503);
  if (!resendKey) return reply("Avisos sin activar");

  async function sendEmail(subject: string, message: string, idempotencyKey: string) {
    // https://resend.com/docs/dashboard/emails/idempotency-keys
    const response = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${resendKey}`,
        "Content-Type": "application/json",
        "Idempotency-Key": idempotencyKey
      },
      body: JSON.stringify({
        from: "Emily Natación <no-reply@correo.emilynatacion.com>",
        to: [recipient],
        subject,
        text: message
      }),
      signal: AbortSignal.timeout(10_000)
    });
    if (!response.ok) throw Error(`Resend: ${response.status}`);
  }

  const weekly = new URL(request.url).searchParams.get("resumen") === "semanal";
  try {
    if (weekly) {
      const [summary] = await database<WeeklySummary[]>("rpc/prepare_weekly_class_summary", {}, {}, "POST");
      if (!summary) return reply("Sin resumen pendiente");
      const start = new Date(`${summary.week_start}T00:00:00Z`);
      const end = new Date(start);
      end.setUTCDate(end.getUTCDate() + 6);
      const date = new Intl.DateTimeFormat("es-CR", { dateStyle: "long", timeZone: "UTC" });
      await sendEmail(
        "Tu agenda semanal de Emily Natación",
        [
          "Hola, Emily.",
          "",
          `Semana del ${date.format(start)} al ${date.format(end)}.`,
          `Clases programadas esta semana: ${summary.scheduled_classes}`,
          `Clases pendientes por reprogramar: ${summary.pending_classes}`,
          "",
          "Ver agenda: https://emilynatacion.com/clases.html#panel"
        ].join("\n"),
        `agenda-emily/${summary.week_start}`
      );
      await database("weekly_class_summaries", { week_start: `eq.${summary.week_start}`, sent_at: "is.null" }, {
        sent_at: new Date().toISOString()
      });
      return reply("Resumen semanal enviado");
    }

    const [cursor] = await database<Cursor[]>("contact_notification_cursor", {
      singleton: "eq.true", select: "through_at,pending_through_at"
    });
    if (!cursor) throw Error("Falta el registro de notificaciones");

    const cutoff = cursor.pending_through_at ?? new Date(Date.now() - 60_000).toISOString();
    if (new Date(cutoff) <= new Date(cursor.through_at)) return reply("Sin avisos");

    const [message] = await database<{ id: string }[]>("contact_messages", {
      select: "id", limit: "1", leido: "eq.false",
      and: `(created_at.gt.${cursor.through_at},created_at.lte.${cutoff})`
    });

    const filter = {
      singleton: "eq.true",
      through_at: `eq.${cursor.through_at}`,
      pending_through_at: cursor.pending_through_at ? `eq.${cursor.pending_through_at}` : "is.null"
    };
    if (!message) {
      await database<Cursor[]>("contact_notification_cursor", filter, {
        through_at: cutoff, pending_through_at: null
      });
      return reply("Sin avisos");
    }

    if (!cursor.pending_through_at) {
      const claimed = await database<Cursor[]>("contact_notification_cursor", filter, {
        pending_through_at: cutoff
      });
      if (!claimed.length) return reply("Aviso en proceso");
    }

    await sendEmail(
      "Hay nuevas solicitudes en Emily Natación",
      `Tenés consultas de contacto o inscripciones en lista de espera. Revisalas en tu panel privado: ${panelUrl}`,
      `contacto-emily/${new Date(cutoff).toISOString()}`
    );

    await database<Cursor[]>("contact_notification_cursor", {
      ...filter, pending_through_at: `eq.${cutoff}`
    }, { through_at: cutoff, pending_through_at: null });
    return reply("Aviso enviado");
  } catch (error) {
    console.error(weekly ? "No se pudo procesar el resumen semanal" : "No se pudo procesar el aviso de contacto", error instanceof Error ? error.message : "error desconocido");
    return reply("No se pudo procesar el aviso", 502);
  }
});
