type Link = {
  order_number: string;
  order_total: number;
  upload_path: string | null;
  received: boolean;
};

const origin = "https://emilynatacion.com";
const limit = 2 * 1024 * 1024;
const bucket = "comprobantes-pago";
const unavailable = "Este enlace venció o ya no está disponible. Pedile a Emily un enlace nuevo.";

const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Headers": "content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store"
};
const reply = (value: object, status = 200) => Response.json(value, { status, headers });

async function sha256(token: string) {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)));
  return Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
}

async function validFile(file: File) {
  if (!file.size || file.size > limit) return false;
  const samples: Record<string, number[]> = {
    "image/jpeg": [0xff, 0xd8, 0xff],
    "image/png": [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a],
    "application/pdf": [0x25, 0x50, 0x44, 0x46, 0x2d]
  };
  const pattern = samples[file.type];
  if (!pattern) return false;
  const bytes = new Uint8Array(await file.slice(0, pattern.length).arrayBuffer());
  return bytes.length === pattern.length && pattern.every((part, index) => bytes[index] === part);
}

Deno.serve(async request => {
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  if (request.method !== "POST") return reply({ error: "Método no permitido." }, 405);
  if (request.headers.has("origin") && request.headers.get("origin") !== origin) {
    return reply({ error: "Abrí el enlace desde la página de Emily Natación." }, 403);
  }
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const dbUrl = Deno.env.get("SUPABASE_URL");
  if (!key || !dbUrl) return reply({ error: "El servicio no está disponible en este momento." }, 503);

  const contentType = request.headers.get("content-type") || "";
  const multipart = contentType.startsWith("multipart/form-data");
  let token: unknown;
  let file: File | null = null;
  try {
    const contentLength = Number(request.headers.get("content-length"));
    const maxBody = multipart ? limit + 16 * 1024 : 2048;
    if (contentLength > maxBody) return reply({ error: "El comprobante debe pesar hasta 2 MB." }, 413);
    const chunks: Uint8Array<ArrayBuffer>[] = [];
    const reader = request.body?.getReader();
    let size = 0;
    if (!reader) throw Error("Sin cuerpo");
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > maxBody) {
        void reader.cancel();
        return reply({ error: "El comprobante debe pesar hasta 2 MB." }, 413);
      }
      chunks.push(new Uint8Array(value));
    }
    const data = new Response(new Blob(chunks), { headers: { "Content-Type": contentType } });
    if (multipart) {
      const form = await data.formData();
      token = form.get("token");
      const candidate = form.get("file");
      if (candidate instanceof File) file = candidate;
    } else {
      token = (await data.json()).token;
    }
  } catch {
    return reply({ error: "No pudimos leer la solicitud." }, 400);
  }

  if (typeof token !== "string" || !/^[0-9a-f]{64}$/.test(token)) {
    return reply({ error: unavailable }, 404);
  }
  const hash = await sha256(token);
  const auth = { Authorization: `Bearer ${key}`, apikey: key };
  async function rpc<T>(name: string, values: object): Promise<T> {
    const response = await fetch(new URL(`/rest/v1/rpc/${name}`, dbUrl), {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify(values),
      signal: AbortSignal.timeout(8000)
    });
    if (!response.ok) throw Error(`RPC ${name}: ${response.status}`);
    return await response.json();
  }

  try {
    const [link] = await rpc<Link[]>("order_receipt_link_details", { p_hash: hash });
    if (!link) return reply({ error: unavailable }, 404);
    const shipment = { number: link.order_number, total: link.order_total, received: link.received };
    if (!multipart || link.received) return reply(shipment);
    if (!link.upload_path) return reply({ error: unavailable }, 404);
    if (!file || !await validFile(file)) return reply({ error: "Elegí un JPG, PNG o PDF válido de hasta 2 MB." }, 400);
    const path = link.upload_path;
    const upload = await fetch(new URL(`/storage/v1/object/${bucket}/${path}`, dbUrl), {
      method: "POST",
      headers: { ...auth, "Content-Type": file.type, "Cache-Control": "no-cache", "x-upsert": "false" },
      body: file,
      signal: AbortSignal.timeout(10000)
    });
    if (!upload.ok) {
      const response = await upload.json().catch(() => ({}));
      const duplicate = upload.status === 409 || String(response.statusCode) === "409" ||
        response.error === "Duplicate" || /already exists/i.test(response.message || "");
      if (!duplicate) throw Error(`Storage: ${upload.status}`);
    }
    const recorded = await rpc<boolean>("store_order_receipt_submit", { p_hash: hash, p_path: path });
    if (!recorded) return reply({ error: unavailable }, 404);
    return reply({ ...shipment, received: true });
  } catch (error) {
    console.error("Fallo al registrar comprobante de pedido", error instanceof Error ? error.message : "Error");
    return reply({ error: "No pudimos completar la solicitud. Intentá de nuevo." }, 503);
  }
});
