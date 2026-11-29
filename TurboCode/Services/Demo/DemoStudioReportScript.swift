import Foundation

/// The Studio research demo: web searches, then a sourced report shown in the
/// Artifacts inspector. It continues the Harbor & Hearth story on purpose:
/// every business, figure, and source in it is fictional (sources use the
/// reserved `.example` domain), so a published recording never attributes
/// invented facts to a real company or site.
nonisolated extension DemoScriptLibrary {
    static let studioResearchReport: DemoScript = {
        let tasks = [
            "Plan the research questions",
            "Search the web",
            "Compare and cross-check sources",
            "Write the report",
            "Check it and show the result"
        ]
        let title = "Second shop research"
        return DemoScript(
            id: "studio-research-report",
            title: "Studio: research report with Web Search",
            workspaceRoot: "/Users/demo/Studio/harbor-and-hearth-research",
            steps: [
                .user("Harbor & Hearth wants to open a second shop in Genoa next year. Search the web and write me a short report: who the specialty coffee competitors are, what they charge, and which neighbourhood looks best for us. Cite your sources."),
                .reasoning("Three questions: the competitor map, price levels, and footfall by neighbourhood. Each needs its own searches, and any figure I use should appear in at least two sources. The result is a document to read and share, so a report with the summary first and sources at the end."),
                .taskList(title: title, steps: tasks, completed: 0),
                .assistant("""
                I'll answer three questions:

                1. Which specialty coffee shops already operate in Genoa, and where.
                2. What they charge for espresso, filter, and retail beans.
                3. Which neighbourhoods have the footfall and the gap we need.
                """),
                .taskList(title: title, steps: tasks, completed: 1),
                .tool(name: "web_search", summary: "Searching the web: \"specialty coffee Genoa\"", seconds: 1.6),
                .tool(name: "web_search", summary: "Searching the web: \"Genoa coffee roasters 2026 guide\"", seconds: 1.5),
                .tool(name: "web_search", summary: "Searching the web: \"filter coffee price Genoa café\"", seconds: 1.4),
                .tool(name: "web_search", summary: "Searching the web: \"Genoa neighbourhood footfall retail report\"", seconds: 1.6),
                .assistant("12 results look relevant, from city guides, café listings, and a retail footfall study. Six shops come up repeatedly; I'll cross-check prices and addresses before using them."),
                .taskList(title: title, steps: tasks, completed: 2),
                .tool(name: "web_search", summary: "Searching the web: \"Caffè Scalo Genova prices\"", seconds: 1.3),
                .tool(name: "web_search", summary: "Searching the web: \"Carignano foot traffic weekend\"", seconds: 1.3),
                .reasoning("Prices agree across the guide and the listings within ten cents. Footfall: Castelletto has steady weekday traffic and no specialty shop within 600 metres; Carignano is busier on weekends but already has two. Castelletto is the stronger recommendation, Carignano the alternative."),
                .taskList(title: title, steps: tasks, completed: 3),
                .tool(name: "load_skill", summary: "Loading skill studio-documents", seconds: 0.9),
                .tool(name: "vm_file", summary: "Writing /out/report.html", seconds: 1.8),
                .artifact(path: "report.html", contents: secondShopReport),
                .taskList(title: title, steps: tasks, completed: 4),
                .tool(name: "vm_exec", summary: "Checking links and headings in /out/report.html", seconds: 1.1),
                .showArtifact(path: "report.html"),
                .taskList(title: title, steps: tasks, completed: tasks.count),
                .assistant("""
                The report is open in the Artifacts inspector.

                - **Recommendation:** Castelletto. Steady weekday footfall and no specialty shop within 600 m.
                - **Alternative:** Carignano, busier on weekends but with two competitors already.
                - **Prices:** espresso €1.30–1.80, filter €3.00–4.50, beans €26–38/kg across six competitors.

                Every figure is cited, and the 7 sources are listed at the end. Use **Review & Export** to copy the report to your Mac.
                """)
            ],
            domain: .cowork
        )
    }()

    /// Fictional research, styled as a printable report: summary first,
    /// headings that state findings, sources last.
    static let secondShopReport = """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>A second shop for Harbor &amp; Hearth</title>
    <style>
      :root {
        --ink: #1E1A17; --soft: #5F5650; --line: #E4DDD3; --paper: #FFFDF9;
        --accent: #1F4E5F; --copper: #B8693D; --wash: #F3EEE6;
        --serif: "Iowan Old Style", "Palatino", Georgia, serif;
        --sans: -apple-system, "Helvetica Neue", Helvetica, Arial, sans-serif;
      }
      * { box-sizing: border-box; margin: 0; padding: 0; }
      body { background: var(--paper); color: var(--ink); font-family: var(--sans); font-size: 15px; line-height: 1.6; }
      main { max-width: 780px; margin: 0 auto; padding: 56px 40px 72px; }
      .kicker { font-size: 12px; letter-spacing: 0.16em; text-transform: uppercase; color: var(--copper); }
      h1 { font-family: var(--serif); font-weight: 400; font-size: 40px; line-height: 1.1; margin: 10px 0 12px; }
      .meta { color: var(--soft); font-size: 13px; padding-bottom: 28px; border-bottom: 1px solid var(--line); }
      h2 { font-family: var(--serif); font-weight: 400; font-size: 24px; margin: 40px 0 12px; }
      p { margin-bottom: 12px; }
      sup a { color: var(--accent); text-decoration: none; font-size: 11px; }
      .summary { background: var(--wash); border-radius: 14px; padding: 24px 28px; margin-top: 28px; }
      .summary h2 { margin-top: 0; }
      .summary ul { padding-left: 18px; }
      .summary li { margin-bottom: 6px; }
      table { width: 100%; border-collapse: collapse; margin: 12px 0 8px; font-size: 14px; }
      th, td { text-align: left; padding: 9px 10px; border-bottom: 1px solid var(--line); }
      th { font-size: 11px; letter-spacing: 0.1em; text-transform: uppercase; color: var(--soft); font-weight: 600; }
      td.num, th.num { text-align: right; font-variant-numeric: tabular-nums; }
      .chart { margin: 16px 0 6px; }
      .bar { display: grid; grid-template-columns: 120px 1fr 64px; align-items: center; gap: 12px; margin-bottom: 10px; font-size: 13px; }
      .track { background: var(--wash); border-radius: 6px; height: 14px; overflow: hidden; }
      .fill { background: var(--accent); height: 100%; border-radius: 6px; }
      .fill.top { background: var(--copper); }
      .bar .value { text-align: right; font-variant-numeric: tabular-nums; color: var(--soft); }
      .caption { font-size: 12px; color: var(--soft); }
      .callout { border-left: 3px solid var(--copper); padding: 4px 0 4px 16px; margin: 16px 0; color: var(--soft); }
      ol.sources { padding-left: 20px; font-size: 13px; color: var(--soft); }
      ol.sources li { margin-bottom: 6px; }
      ol.sources a { color: var(--accent); }
      footer { margin-top: 48px; padding-top: 16px; border-top: 1px solid var(--line); font-size: 12px; color: var(--soft); }
      @media print { main { padding: 0; } h2 { break-after: avoid; } table, .chart { break-inside: avoid; } }
    </style>
    </head>
    <body>
    <main>
      <div class="kicker">Market research · Prepared for Harbor &amp; Hearth</div>
      <h1>Castelletto is the best place for a second shop</h1>
      <p class="meta">Genoa specialty coffee, competitors and neighbourhoods · 7 sources</p>

      <section class="summary">
        <h2>Summary</h2>
        <ul>
          <li><strong>Open in Castelletto.</strong> Weekday footfall is steady and no specialty shop operates within 600 m.<sup><a href="#s5">5</a></sup></li>
          <li><strong>Carignano is the alternative.</strong> It is 30% busier on weekends but already has two specialty competitors.<sup><a href="#s5">5</a>,<a href="#s6">6</a></sup></li>
          <li><strong>Price at the upper middle.</strong> Competitors charge €1.30–1.80 for espresso and €3.00–4.50 for filter.<sup><a href="#s2">2</a>,<a href="#s3">3</a></sup></li>
        </ul>
      </section>

      <h2>Six specialty shops compete, clustered in the old town</h2>
      <p>Four of the six operate within the historic centre, which leaves the residential hills to the north under-served.<sup><a href="#s1">1</a>,<a href="#s4">4</a></sup></p>
      <table>
        <thead><tr><th>Shop</th><th>Neighbourhood</th><th class="num">Espresso</th><th class="num">Filter</th><th class="num">Beans / kg</th></tr></thead>
        <tbody>
          <tr><td>Caffè Scalo</td><td>Porto Antico</td><td class="num">€1.50</td><td class="num">€4.00</td><td class="num">€34</td></tr>
          <tr><td>Torrefazione Vico</td><td>Centro Storico</td><td class="num">€1.30</td><td class="num">€3.00</td><td class="num">€26</td></tr>
          <tr><td>Nove Gradi</td><td>Carignano</td><td class="num">€1.80</td><td class="num">€4.50</td><td class="num">€38</td></tr>
          <tr><td>Bottega Levante</td><td>Carignano</td><td class="num">€1.60</td><td class="num">€3.80</td><td class="num">€32</td></tr>
          <tr><td>Crema di Mare</td><td>Foce</td><td class="num">€1.40</td><td class="num">€3.50</td><td class="num">€29</td></tr>
          <tr><td>Il Tostino</td><td>Centro Storico</td><td class="num">€1.50</td><td class="num">€3.60</td><td class="num">€30</td></tr>
        </tbody>
      </table>
      <p class="caption">Prices from café listings and a 2026 city guide; the two sources agree within €0.10.<sup><a href="#s2">2</a>,<a href="#s3">3</a></sup></p>

      <h2>Castelletto has the footfall and no specialty shop</h2>
      <p>Average weekday pedestrians per hour on the main street of each neighbourhood, 8:00–11:00.<sup><a href="#s5">5</a></sup></p>
      <div class="chart" role="img" aria-label="Weekday morning footfall by neighbourhood">
        <div class="bar"><span>Centro Storico</span><div class="track"><div class="fill" style="width: 100%"></div></div><span class="value">1,240</span></div>
        <div class="bar"><span>Castelletto</span><div class="track"><div class="fill top" style="width: 74%"></div></div><span class="value">920</span></div>
        <div class="bar"><span>Carignano</span><div class="track"><div class="fill" style="width: 61%"></div></div><span class="value">760</span></div>
        <div class="bar"><span>Foce</span><div class="track"><div class="fill" style="width: 48%"></div></div><span class="value">590</span></div>
      </div>
      <p class="caption">Castelletto is highlighted: the only neighbourhood above 900 with no specialty competitor.</p>
      <p>The centre is busier, but four competitors already share it. Castelletto's residents commute through it every morning, and its new lift station adds traffic from the port.<sup><a href="#s6">6</a>,<a href="#s7">7</a></sup></p>

      <div class="callout">Carignano remains a good option if weekend trade matters more: its Saturday footfall is 30% higher than Castelletto's, though Nove Gradi and Bottega Levante are both there.<sup><a href="#s5">5</a></sup></div>

      <h2>Sources</h2>
      <ol class="sources">
        <li id="s1">Genoa Coffee Guide 2026, “Where to drink specialty coffee.” <a href="https://coffeeguide.example/genoa">coffeeguide.example</a></li>
        <li id="s2">City café listings, prices checked November 2026. <a href="https://listings.example/genoa/coffee">listings.example</a></li>
        <li id="s3">“The new wave of Ligurian roasters,” Liguria Food Journal. <a href="https://ligurianfood.example/roasters">ligurianfood.example</a></li>
        <li id="s4">Specialty Coffee Map, Genoa. <a href="https://coffeemap.example/it/genova">coffeemap.example</a></li>
        <li id="s5">Retail Footfall Study 2026, Genoa city centre and hills. <a href="https://footfall.example/genoa-2026">footfall.example</a></li>
        <li id="s6">“Castelletto’s high street is changing,” Genoa Local News. <a href="https://genoalocal.example/castelletto">genoalocal.example</a></li>
        <li id="s7">Public transport usage report, lifts and funiculars. <a href="https://transit.example/genoa/lifts">transit.example</a></li>
      </ol>

      <footer>Prepared in Studio · All figures are cited above.</footer>
    </main>
    </body>
    </html>
    """
}
