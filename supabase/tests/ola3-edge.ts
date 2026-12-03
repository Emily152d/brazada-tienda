// Ejecutar con Deno y SUPABASE_URL/SUPABASE_ANON_KEY/SUPABASE_SERVICE_ROLE_KEY de un proyecto local.
// El proveedor se simula en memoria. Solo se conecta al puerto local de Supabase.
const url = Deno.env.get("SUPABASE_URL") || "";
if (!["127.0.0.1", "localhost"].includes(new URL(url).hostname)) throw Error("Se requiere Supabase local");
const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const anon = Deno.env.get("SUPABASE_ANON_KEY") || "";
Deno.env.set("LOVABLE_API_KEY", "solo-prueba-local");

function check(value: unknown, message: string): asserts value {
  if (!value) throw Error(message);
}
function headers(key: string) {
  return { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" };
}
const nativeFetch = globalThis.fetch.bind(globalThis);
const nativeTimeout = AbortSignal.timeout.bind(AbortSignal);
let slow = false, providerCalls = 0;
globalThis.fetch = async (input, init) => {
  if (String(input) === "https://ai.gateway.lovable.dev/v1/responses") {
    providerCalls++;
    if (slow) {
      const signal = init?.signal;
      check(signal, "F16: el proveedor recibe señal de timeout");
      return await new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason), { once: true }));
    }
    const event = { type: "response.output_text.delta", delta: JSON.stringify({
      clases: 4, personas: 1, precio: 37000, tipo_clase: "Principiantes", razon: "Prueba sintética", consejo: "Practicá con calma."
    }) };
    return new Response(`data: ${JSON.stringify(event)}\n\n`);
  }
  check(new URL(String(input)).origin === new URL(url).origin, "La prueba solo permite red local");
  return await nativeFetch(input, init);
};
AbortSignal.timeout = (ms) => nativeTimeout(ms === 20000 ? 30 : ms);

type Handler = (request: Request) => Response | Promise<Response>;
let handler: Handler;
Object.defineProperty(Deno, "serve", { value: (fn: Handler) => { handler = fn; } });
const localRequest = (body: BodyInit, origin = "https://emilynatacion.com") => new Request(url, {
  method: "POST", headers: body instanceof FormData ? { origin } : { origin, "Content-Type": "application/json" }, body
});

await import("../functions/recomendar/index.ts");
check((await handler!(localRequest("{}", "https://pruebas.example.invalid"))).status === 403, "F16: origen rechazado");
check((await handler!(localRequest(JSON.stringify({ objetivos: "x".repeat(33000) })))).status === 413, "F16: cuerpo grande");
check(providerCalls === 0, "F16: no se llama al proveedor antes de validar");
check((await handler!(localRequest(JSON.stringify({ objetivos: "Nadar", personas: 1 })))).status === 200, "F16: recomendación válida");
slow = true;
check((await handler!(localRequest("{}"))).status === 504, "F16: timeout devuelve 504");

slow = false;
for (let remaining = 0; remaining < 4; remaining++) {
  check((await handler!(localRequest("{}"))).status === 200, "F16: solicitudes dentro de la cuota");
}
check((await handler!(localRequest("{}"))).status === 429 && Number(providerCalls) === 6,
  "F16: el exceso de cuota no llega al proveedor");

const weak = await nativeFetch(`${url}/auth/v1/signup`, {
  method: "POST", headers: headers(anon), body: JSON.stringify({ email: "clave-debil@example.com", password: "siete77" })
});
check(weak.status === 422 && (await weak.json()).error_code === "weak_password", "F09: Auth rechaza una contraseña de siete caracteres");

const id = crypto.randomUUID();
const token = Array.from(crypto.getRandomValues(new Uint8Array(32)), b => b.toString(16).padStart(2, "0")).join("");
const tokenHash = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token))),
  b => b.toString(16).padStart(2, "0")).join("");
const created = await nativeFetch(`${url}/rest/v1/store_orders`, {
  method: "POST", headers: headers(service), body: JSON.stringify({
    id, number: "BRZ-" + id.replaceAll("-", "").slice(0, 12).toUpperCase(), customer_name: "Prueba local",
    phone: "20000001", delivery: "clase", items: [], subtotal: 1, total: 1, status: "confirmado",
    receipt_link_hash: tokenHash, receipt_link_expires_at: new Date(Date.now() + 3600000).toISOString(),
    receipt_upload_slot: crypto.randomUUID()
  })
});
check(created.ok, `F06: pedido sintético HTTP ${created.status}`);
await import("../functions/comprobante-pedido/index.ts");
function receipt(text: string) {
  const form = new FormData();
  form.set("token", token);
  form.set("file", new File([`%PDF-1.4\n${text}`], "sintetico.pdf", { type: "application/pdf" }));
  return localRequest(form);
}
check((await handler!(receipt("Primero"))).status === 200, "F06: vincula binario de Storage");
check((await handler!(receipt("Primero"))).status === 200, "F06: mismo archivo es idempotente");
check((await handler!(receipt("Segundo"))).status === 409, "F06: un archivo distinto no se confirma");
const order = await nativeFetch(`${url}/rest/v1/store_orders?id=eq.${id}&select=receipt_path`, { headers: headers(service) });
check((await order.json())[0].receipt_path.split("/").at(-1).length === 64, "F06: la ruta lleva SHA-256");

console.log("Aprobadas: F06 con Storage real, F09 con Auth real y F16 con Supabase local y proveedor simulado.");
