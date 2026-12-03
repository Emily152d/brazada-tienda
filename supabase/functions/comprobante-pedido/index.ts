type Receipt = {
  upload_path: string | null;
  received: boolean;
};
type Link = Receipt & { order_number: string; order_total: number };

const origin = "https://emilynatacion.com";
const limit = 2 * 1024 * 1024;
const bucket = "comprobantes-pago";
const orderChanged = "El pedido cambió. Actualizá Mis pedidos e intentá de nuevo.";
const unavailable = "Este enlace venció o ya no está disponible. Pedile a Emily un enlace nuevo.";

const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Headers": "authorization, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store"
};
const reply = (value: object, status = 200) => Response.json(value, { status, headers });

async function sha256(content: BufferSource) {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", content));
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
  let number: FormDataEntryValue | null = null;
  let revision: FormDataEntryValue | null = null;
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
      number = form.get("order");
      revision = form.get("revision");
      const candidate = form.get("file");
      if (candidate instanceof File) file = candidate;
    } else {
      token = (await data.json()).token;
    }
  } catch {
    return reply({ error: "No pudimos leer la solicitud." }, 400);
  }

  const serviceAuth = { Authorization: `Bearer ${key}`, apikey: key };
  async function rpc(name: string, values: object, auth = serviceAuth) {
    return await fetch(new URL(`/rest/v1/rpc/${name}`, dbUrl), {
      method: "POST",
      headers: { ...auth, "Content-Type": "application/json" },
      body: JSON.stringify(values),
      signal: AbortSignal.timeout(8000)
    });
  }
  async function rpcData<T>(name: string, values: object): Promise<T> {
    const response = await rpc(name, values);
    if (!response.ok) throw Error(`RPC ${name}: ${response.status}`);
    return await response.json();
  }

  async function storedDigest(path: string) {
    const response = await fetch(new URL(`/storage/v1/object/${bucket}/${path}`, dbUrl), {
      headers: serviceAuth, signal: AbortSignal.timeout(8000)
    });
    if (!response.ok) throw Error(`Storage: ${response.status}`);
    return sha256(await response.arrayBuffer());
  }

  async function saveFile(path: string, file: File, digest: string) {
    const upload = await fetch(new URL(`/storage/v1/object/${bucket}/${path}`, dbUrl), {
      method: "POST",
      headers: { ...serviceAuth, "Content-Type": file.type, "Cache-Control": "no-cache", "x-upsert": "false" },
      body: file,
      signal: AbortSignal.timeout(10000)
    });
    if (upload.ok) return;
    const response = await upload.json().catch(() => ({}));
    const duplicate = upload.status === 409 || String(response.statusCode) === "409" ||
      response.error === "Duplicate" || /already exists/i.test(response.message || "");
    if (!duplicate || await storedDigest(path) !== digest) throw Error(`Storage: ${upload.status}`);
  }

  try {
    if (number !== null || revision !== null) {
      if (typeof number !== "string" || !/^BRZ-[0-9A-F]{12}$/.test(number) ||
          typeof revision !== "string" || !/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(revision)) {
        return reply({ error: orderChanged }, 409);
      }
      const Authorization = request.headers.get("authorization");
      if (!Authorization?.startsWith("Bearer ")) return reply({ error: "Ingresá de nuevo para adjuntar el comprobante." }, 401);
      const apikey = Deno.env.get("SUPABASE_ANON_KEY");
      if (!apikey) return reply({ error: "El servicio no está disponible en este momento." }, 503);
      const credentials = { Authorization, apikey };
      const params = { p_number: number, p_revision: revision };
      const details = await rpc("account_order_receipt_details", params, credentials);
      if (details.status === 401 || details.status === 403) return reply({ error: "Ingresá de nuevo para adjuntar el comprobante." }, 401);
      if (!details.ok) throw Error(`RPC account_order_receipt_details: ${details.status}`);
      const [receipt]: Receipt[] = await details.json();
      if (!receipt) return reply({ error: orderChanged }, 409);
      if (!receipt.upload_path) return reply({ error: orderChanged }, 409);
      if (!file || !await validFile(file)) return reply({ error: "Elegí un JPG, PNG o PDF válido de hasta 2 MB." }, 400);
      const digest = await sha256(await file.arrayBuffer());
      if (receipt.received) return await storedDigest(receipt.upload_path) === digest
        ? reply({ received: true }) : reply({ error: "Ya se recibió un archivo distinto para este pedido." }, 409);
      await saveFile(`${receipt.upload_path}/${digest}`, file, digest);
      const saved = await rpc("submit_account_order_receipt", { ...params, p_digest: digest }, credentials);
      if (saved.status === 401 || saved.status === 403) return reply({ error: "Ingresá de nuevo para adjuntar el comprobante." }, 401);
      if (!saved.ok) throw Error(`RPC submit_account_order_receipt: ${saved.status}`);
      if (!await saved.json()) return reply({ error: orderChanged }, 409);
      return reply({ received: true });
    }

    if (typeof token !== "string" || !/^[0-9a-f]{64}$/.test(token)) {
      return reply({ error: unavailable }, 404);
    }
    const hash = await sha256(new TextEncoder().encode(token));
    const [link] = await rpcData<Link[]>("order_receipt_link_details", { p_hash: hash });
    if (!link) return reply({ error: unavailable }, 404);
    const shipment = { number: link.order_number, total: link.order_total, received: link.received };
    if (!multipart) return reply(shipment);
    if (!link.upload_path) return reply({ error: unavailable }, 404);
    if (!file || !await validFile(file)) return reply({ error: "Elegí un JPG, PNG o PDF válido de hasta 2 MB." }, 400);
    const digest = await sha256(await file.arrayBuffer());
    if (link.received) return await storedDigest(link.upload_path) === digest
      ? reply(shipment) : reply({ error: "Ya se recibió un archivo distinto para este pedido." }, 409);
    await saveFile(`${link.upload_path}/${digest}`, file, digest);
    const recorded = await rpcData<boolean>("record_link_order_receipt", { p_hash: hash, p_digest: digest });
    if (!recorded) return reply({ error: unavailable }, 404);
    return reply({ ...shipment, received: true });
  } catch (error) {
    console.error("Fallo al registrar comprobante de pedido", error instanceof Error ? error.message : "Error");
    return reply({ error: "No pudimos completar la solicitud. Intentá de nuevo." }, 503);
  }
});
