# Génère assets/logo.svg et assets/banner.svg (empreinte qui s'évapore).
# Usage : elixir assets/gen_art.exs assets
[out] = System.argv()
File.mkdir_p!(out)

defmodule Art do
  def f(x), do: :erlang.float_to_binary(x * 1.0, decimals: 1)

  # Crêtes d'une empreinte en boucle : arcs emboîtés, jambes qui descendent
  # en s'écartant légèrement, coupures aléatoires (dasharray) comme une
  # vraie empreinte.
  def ridges(cx, cy, n, sp, leg, seed) do
    :rand.seed(:exsss, {seed, seed * 7, seed * 13})

    loops =
    for i <- 0..(n - 1) do
      rx = 5 + i * sp
      ry = rx * 1.18
      # Toutes les jambes descendent jusqu'à la même base.
      l = leg
      drift = i * 0.9
      wob = fn -> (:rand.uniform() - 0.5) * sp * 0.5 end

      d =
        "M #{f(cx - rx - drift + wob.())} #{f(cy + l)} " <>
          "C #{f(cx - rx - drift * 0.5)} #{f(cy + l * 0.55)}, #{f(cx - rx)} #{f(cy + l * 0.2)}, #{f(cx - rx)} #{f(cy)} " <>
          "A #{f(rx)} #{f(ry)} 0 0 1 #{f(cx + rx)} #{f(cy)} " <>
          "C #{f(cx + rx)} #{f(cy + l * 0.25)}, #{f(cx + rx + drift * 0.6)} #{f(cy + l * 0.6)}, #{f(cx + rx + drift + wob.())} #{f(cy + l * 1.05)}"

      dash =
        Enum.map_join(1..8, " ", fn _ ->
          "#{round(30 + :rand.uniform() * 170)} #{round(5 + :rand.uniform() * 9)}"
        end)

      {d, dash}
    end

    # Sous la boucle : crêtes transversales, légèrement bombées, qui
    # traversent toute l'empreinte (coupées par le contour).
    base = cy + leg + sp * 0.9
    half = 5 + n * sp + 60

    sweeps =
      for j <- 0..9 do
        y = base + j * sp
        bow = 16 - j * 1.6
        tilt = (:rand.uniform() - 0.5) * 6

        d =
          "M #{f(cx - half)} #{f(y + tilt)} " <>
            "C #{f(cx - half * 0.4)} #{f(y - bow)}, #{f(cx + half * 0.4)} #{f(y - bow)}, #{f(cx + half)} #{f(y - tilt)}"

        dash =
          Enum.map_join(1..6, " ", fn _ ->
            "#{round(40 + :rand.uniform() * 180)} #{round(5 + :rand.uniform() * 9)}"
          end)

        {d, dash}
      end

    loops ++ sweeps
  end

  def ridge_paths(ridges, width) do
    Enum.map_join(ridges, "\n", fn {d, dash} ->
      ~s(<path d="#{d}" stroke-dasharray="#{dash}" stroke-width="#{width}"/>)
    end)
  end

  # Particules de fumée : partent de l'empreinte vers la droite en montant,
  # de plus en plus petites et transparentes.
  def particles(x0, y0, x1, spread, count, seed, rmax) do
    :rand.seed(:exsss, {seed, 3, 5})

    Enum.map_join(1..count, "\n", fn _ ->
      t = :rand.uniform()
      x = x0 + (x1 - x0) * t
      y = y0 + (:rand.normal() * spread) - t * spread * 0.9
      r = rmax * (1 - t * 0.75) * (0.3 + :rand.uniform() * 0.7)
      o = 0.75 * (1 - t) * (0.3 + :rand.uniform() * 0.7)
      ~s(<circle cx="#{f(x)}" cy="#{f(y)}" r="#{f(r)}" opacity="#{:erlang.float_to_binary(o, decimals: 2)}"/>)
    end)
  end

  def defs(id, x_crisp_end, x_smoke_start, scale) do
    """
    <linearGradient id="#{id}-ink" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#f6ead3"/>
      <stop offset="0.55" stop-color="#e2c08f"/>
      <stop offset="1" stop-color="#b9783f"/>
    </linearGradient>
    <linearGradient id="#{id}-fade" gradientUnits="userSpaceOnUse" x1="#{x_crisp_end - 120}" y1="0" x2="#{x_crisp_end + 60}" y2="0">
      <stop offset="0" stop-color="#fff"/>
      <stop offset="1" stop-color="#000"/>
    </linearGradient>
    <linearGradient id="#{id}-rise" gradientUnits="userSpaceOnUse" x1="#{x_smoke_start - 80}" y1="0" x2="#{x_smoke_start + 90}" y2="0">
      <stop offset="0" stop-color="#000"/>
      <stop offset="1" stop-color="#fff"/>
    </linearGradient>
    <mask id="#{id}-crisp-mask"><rect x="-2000" y="-2000" width="6000" height="6000" fill="url(##{id}-fade)"/></mask>
    <mask id="#{id}-smoke-mask"><rect x="-2000" y="-2000" width="6000" height="6000" fill="url(##{id}-rise)"/></mask>
    <filter id="#{id}-smoke" x="-30%" y="-30%" width="160%" height="160%">
      <feTurbulence type="fractalNoise" baseFrequency="0.011 0.026" numOctaves="3" seed="7" result="n"/>
      <feDisplacementMap in="SourceGraphic" in2="n" scale="#{scale}" xChannelSelector="R" yChannelSelector="G" result="d"/>
      <feGaussianBlur in="d" stdDeviation="#{scale / 14}"/>
    </filter>
    <filter id="#{id}-haze" x="-50%" y="-50%" width="200%" height="200%">
      <feGaussianBlur stdDeviation="#{scale / 4}"/>
    </filter>
    <filter id="#{id}-glow" x="-20%" y="-20%" width="140%" height="140%">
      <feGaussianBlur stdDeviation="2.2" result="b"/>
      <feMerge><feMergeNode in="b"/><feMergeNode in="SourceGraphic"/></feMerge>
    </filter>
    """
  end

  # Empreinte complète : moitié nette, moitié fumée, halo, particules.
  def print(id, ridges, width, clip, particles) do
    """
    <g clip-path="url(##{id}-clip)" fill="none" stroke="url(##{id}-ink)" stroke-linecap="round">
      <g mask="url(##{id}-crisp-mask)" filter="url(##{id}-glow)">
    #{ridge_paths(ridges, width)}
      </g>
    </g>
    <g mask="url(##{id}-smoke-mask)" fill="none" stroke="url(##{id}-ink)" stroke-linecap="round" opacity="0.85">
      <g filter="url(##{id}-smoke)">
        <g clip-path="url(##{id}-clip)">
    #{ridge_paths(ridges, width * 0.9)}
        </g>
      </g>
    </g>
    <g mask="url(##{id}-smoke-mask)" filter="url(##{id}-haze)" opacity="0.35" fill="none" stroke="#d9a86a" stroke-width="#{width * 3}">
      <g clip-path="url(##{id}-clip)">#{ridges |> Enum.take_every(3) |> ridge_paths(width * 3)}</g>
    </g>
    <g fill="#ecd3a8">
    #{particles}
    </g>
    <clipPath id="#{id}-clip">#{clip}</clipPath>
    """
  end
end

# -- logo ----------------------------------------------------------------
{cx, cy} = {236, 224}
ridges = Art.ridges(cx, cy, 14, 12.5, 70, 42)

logo = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512" role="img" aria-label="sfumato">
  <defs>
    <radialGradient id="bg" cx="0.42" cy="0.42" r="0.75">
      <stop offset="0" stop-color="#2d2119"/>
      <stop offset="0.6" stop-color="#1a130e"/>
      <stop offset="1" stop-color="#0e0a07"/>
    </radialGradient>
#{Art.defs("l", 250, 230, 34)}
  </defs>
  <rect width="512" height="512" rx="112" fill="url(#bg)"/>
  <g transform="rotate(-9 #{cx} #{cy})">
#{Art.print("l", ridges, 6.5, ~s(<ellipse cx="#{cx}" cy="#{cy + 46}" rx="168" ry="196"/>), Art.particles(330, 230, 470, 46, 70, 9, 5.5))}
  </g>
  <rect x="3" y="3" width="506" height="506" rx="110" fill="none" stroke="#e2c08f" stroke-opacity="0.12" stroke-width="2"/>
</svg>
"""

File.write!(Path.join(out, "logo.svg"), logo)

# -- bannière ------------------------------------------------------------
{bx, by} = {250, 196}
bridges = Art.ridges(bx, by, 15, 11.5, 64, 42)

texts = [
  {"banner.svg",
   %{
     label: "sfumato: erase your footprint on GitHub",
     tagline: "Erase your footprint on GitHub.",
     etym: "sfumato (it.): “vanished like smoke”, Leonardo da Vinci's technique",
     term: "exposed emails · PRs · old commits"
   }},
  {"banner.fr.svg",
   %{
     label: "sfumato : efface ton empreinte sur GitHub",
     tagline: "Efface ton empreinte sur GitHub.",
     etym: "sfumato (it.) : « évanoui comme la fumée », la technique de Léonard de Vinci",
     term: "emails exposés · PR · anciens commits"
   }}
]

for {file, t} <- texts do
banner = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 420" width="1280" height="420" role="img" aria-label="#{t.label}">
  <defs>
    <radialGradient id="bbg" cx="0.22" cy="0.45" r="0.95">
      <stop offset="0" stop-color="#2e2219"/>
      <stop offset="0.5" stop-color="#1b140f"/>
      <stop offset="1" stop-color="#0d0907"/>
    </radialGradient>
    <linearGradient id="word" x1="0" y1="0" x2="1" y2="0.4">
      <stop offset="0" stop-color="#f8eedb"/>
      <stop offset="0.6" stop-color="#e7c695"/>
      <stop offset="1" stop-color="#c58a4e"/>
    </linearGradient>
    <linearGradient id="wordfade" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="#fff"/>
      <stop offset="0.82" stop-color="#fff"/>
      <stop offset="1" stop-color="#fff" stop-opacity="0.35"/>
    </linearGradient>
    <mask id="wmask"><rect x="0" y="0" width="1280" height="420" fill="url(#wordfade)"/></mask>
    <filter id="grain" x="0" y="0" width="100%" height="100%">
      <feTurbulence type="fractalNoise" baseFrequency="0.9" numOctaves="2" seed="3"/>
      <feColorMatrix values="0 0 0 0 0.9  0 0 0 0 0.8  0 0 0 0 0.65  0 0 0 0.05 0"/>
    </filter>
    <filter id="mist" x="0" y="0" width="100%" height="100%">
      <feTurbulence type="fractalNoise" baseFrequency="0.004 0.012" numOctaves="4" seed="11"/>
      <feColorMatrix values="0 0 0 0 0.85  0 0 0 0 0.68  0 0 0 0 0.45  0 0 0 0.55 -0.18"/>
      <feGaussianBlur stdDeviation="6"/>
    </filter>
    <linearGradient id="mistfade" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0" stop-color="#000"/>
      <stop offset="0.22" stop-color="#fff"/>
      <stop offset="0.7" stop-color="#fff" stop-opacity="0.5"/>
      <stop offset="1" stop-color="#000"/>
    </linearGradient>
    <mask id="mistmask"><rect width="1280" height="420" fill="url(#mistfade)"/></mask>
    <filter id="textsmoke" x="-5%" y="-30%" width="110%" height="160%">
      <feTurbulence type="fractalNoise" baseFrequency="0.02 0.05" numOctaves="2" seed="4" result="n"/>
      <feDisplacementMap in="SourceGraphic" in2="n" scale="5" xChannelSelector="R" yChannelSelector="G"/>
    </filter>
#{Art.defs("b", 262, 245, 30)}
  </defs>

  <rect width="1280" height="420" fill="url(#bbg)"/>
  <rect width="1280" height="420" filter="url(#mist)" mask="url(#mistmask)" opacity="0.55"/>

  <g transform="rotate(-9 #{bx} #{by})">
#{Art.print("b", bridges, 5.6, ~s(<ellipse cx="#{bx}" cy="#{by + 42}" rx="158" ry="182"/>), Art.particles(345, 200, 560, 52, 110, 21, 5))}
  </g>

  <g font-family="Georgia, 'Iowan Old Style', 'Palatino Linotype', 'Book Antiqua', serif">
    <text x="520" y="214" font-size="132" font-style="italic" letter-spacing="2" fill="url(#word)" mask="url(#wmask)" filter="url(#textsmoke)">sfumato</text>
    <text x="526" y="270" font-size="31" fill="#efe0c4" fill-opacity="0.9">#{t.tagline}</text>
    <text x="526" y="96" font-size="17" font-style="italic" fill="#e2c08f" fill-opacity="0.55">#{t.etym}</text>
  </g>
  <g font-family="ui-monospace, 'Cascadia Code', Consolas, 'SFMono-Regular', Menlo, monospace" font-size="17">
    <text x="527" y="326" fill="#d7a35f" fill-opacity="0.9">❯ <tspan fill="#efe0c4" fill-opacity="0.75">#{t.term}</tspan>  →  <tspan fill="#f3dcb0">noreply</tspan></text>
  </g>
  <line x1="526" y1="292" x2="980" y2="292" stroke="#e2c08f" stroke-opacity="0.18"/>
  <rect width="1280" height="420" filter="url(#grain)"/>
</svg>
"""

File.write!(Path.join(out, file), banner)
end
IO.puts("ok")
