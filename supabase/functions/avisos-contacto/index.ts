type Cursor = { through_at: string; pending_through_at: string | null };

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
  if (!serviceKey || !dbUrl || !recipient) {
    return reply("Configuración incompleta", 503);
  }
  if (!resendKey) return reply("Avisos sin activar");

  // Supabase REST usa la credencial de servidor. La clave nunca sale al navegador.
  async function database<T>(table: string, params: Record<string, string>, data?: object): Promise<T> {
    const url = new URL(`/rest/v1/${table}`, dbUrl);
    url.search = new URLSearchParams(params).toString();
    const result = await fetch(url, {
      method: data ? "PATCH" : "GET",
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

  try {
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

    // https://resend.com/docs/dashboard/emails/idempotency-keys
    const response = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${resendKey}`,
        "Content-Type": "application/json",
        "Idempotency-Key": `contacto-emily/${new Date(cutoff).toISOString()}`
      },
      body: JSON.stringify({
        from: "Emily Natación <no-reply@correo.emilynatacion.com>",
        to: [recipient],
        subject: "Hay nuevas solicitudes en Emily Natación",
        text: `Tenés consultas de contacto o inscripciones en lista de espera. Revisalas en tu panel privado: ${panelUrl}`
      }),
      signal: AbortSignal.timeout(10_000)
    });
    if (!response.ok) throw Error(`Resend: ${response.status}`);

    await database<Cursor[]>("contact_notification_cursor", {
      ...filter, pending_through_at: `eq.${cutoff}`
    }, { through_at: cutoff, pending_through_at: null });
    return reply("Aviso enviado");
  } catch (error) {
    console.error("No se pudo procesar el aviso de contacto", error instanceof Error ? error.message : "error desconocido");
    return reply("No se pudo procesar el aviso", 502);
  }
});
