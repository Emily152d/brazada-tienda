(() => {
  const forecastURL = "https://zdrtfhnppwvoxnphfnkg.supabase.co/functions/v1/pronostico";
  const localDate = new Intl.DateTimeFormat("en-CA", {
    timeZone: "America/Costa_Rica",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  });
  const formatDate = (date) => {
    const parts = Object.fromEntries(localDate.formatToParts(date).map(({type,value}) => [type,value]));
    return [parts.year,parts.month,parts.day].join("-");
  };
  const dayMilliseconds = 24 * 60 * 60 * 1000;
  const secondsPerHour = 60 * 60;
  let forecast;

  function getForecast() {
    forecast ??= fetch(forecastURL, { signal: AbortSignal.timeout(6000) })
      .then((response) => response.ok ? response.json() : null)
      .catch(() => null);
    return forecast;
  }

  function validChance(value) {
    return Number.isInteger(value) && value >= 0 && value <= 100;
  }

  class RainForecast extends HTMLElement {
    async connectedCallback() {
      const isTomorrow = this.hasAttribute("tomorrow");
      const now = Date.now();
      const starts = Date.parse(this.getAttribute("starts-at"));
      const date = isTomorrow ? now + dayMilliseconds : starts;
      if (!Number.isFinite(date) || date < now ||
          formatDate(date) > formatDate(now + 2 * dayMilliseconds)) return;

      const data = await getForecast();
      const entry = data?.days?.find((day) => day.date === formatDate(date));
      const hour = Math.floor(starts / 1000 / secondsPerHour) * secondsPerHour;
      const chance = isTomorrow ? entry?.chance : entry?.hours?.find((time) => time.epoch === hour)?.chance;
      if (!this.isConnected || !validChance(chance)) return;

      if (isTomorrow) {
        this.querySelector("[data-rain-chance]").textContent = chance + " % de probabilidad de lluvia";
        this.closest("section").hidden = false;
      } else {
        this.textContent = chance + " % de probabilidad de lluvia a la hora de inicio.";
      }
      this.hidden = false;
    }
  }

  customElements.define("emily-rain", RainForecast);
})();
