type ProviderDay = {
  date: string;
  day?: { daily_chance_of_rain?: number };
  hour?: { time_epoch?: number; chance_of_rain?: number }[];
};

type Forecast = {
  days: {
    date: string;
    chance: number | null;
    hours: { epoch: number; chance: number }[];
  }[];
};

const poolCoordinates = "9.9173,-83.9978";
const cacheSeconds = 15 * 60;
const corsHeaders = { "Access-Control-Allow-Origin": "*" };
let cached: { forecast: Forecast; expiresAt: number } | undefined;
let inFlight: Promise<Forecast> | undefined;

function isPercentage(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 &&
    value <= 100;
}

async function fetchForecast(key: string): Promise<Forecast> {
  const url = new URL("https://api.weatherapi.com/v1/forecast.json");
  url.search = new URLSearchParams({
    key,
    q: poolCoordinates,
    days: "3",
    aqi: "no",
    alerts: "no",
  }).toString();

  const response = await fetch(url, { signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error("WeatherAPI HTTP " + response.status);

  const data = await response.json();
  if (!Array.isArray(data.forecast?.forecastday)) {
    throw new Error("WeatherAPI no devolvió el pronóstico");
  }
  const days = (data.forecast.forecastday as ProviderDay[]).map((entry) => ({
    date: entry.date,
    chance: isPercentage(entry.day?.daily_chance_of_rain)
      ? entry.day.daily_chance_of_rain
      : null,
    hours: (entry.hour ?? []).flatMap((hour) =>
      typeof hour.time_epoch === "number" &&
        Number.isInteger(hour.time_epoch) && isPercentage(hour.chance_of_rain)
        ? [{ epoch: hour.time_epoch, chance: hour.chance_of_rain }]
        : []
    ),
  }));
  return { days };
}

async function forecastForPool(key: string): Promise<Forecast> {
  if (cached && cached.expiresAt > Date.now()) return cached.forecast;
  inFlight ??= fetchForecast(key).then((forecast) => {
    cached = { forecast, expiresAt: Date.now() + cacheSeconds * 1000 };
    return forecast;
  }).finally(() => {
    inFlight = undefined;
  });
  return await inFlight;
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") {
    return new Response(null, {
      headers: {
        ...corsHeaders,
        "Access-Control-Allow-Methods": "GET, OPTIONS",
      },
    });
  }
  if (request.method !== "GET") {
    return new Response(null, { status: 405, headers: corsHeaders });
  }

  const key = Deno.env.get("WEATHERAPI_KEY");
  if (!key) return new Response(null, { status: 503, headers: corsHeaders });

  try {
    const forecast = await forecastForPool(key);
    return Response.json(forecast, {
      headers: {
        ...corsHeaders,
        "Cache-Control": "public, max-age=" + cacheSeconds,
      },
    });
  } catch {
    return new Response(null, { status: 503, headers: corsHeaders });
  }
});
