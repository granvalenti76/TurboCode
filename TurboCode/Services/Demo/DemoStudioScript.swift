import Foundation

/// The Studio demo: a one-page website built in the VM, then shown in the
/// Artifacts inspector. Kept apart from the coding scripts because most of it
/// is the page itself, which the inspector previews as a real file.
nonisolated extension DemoScriptLibrary {
    static let studioLandingPage: DemoScript = {
        let tasks = [
            "Load the web design skill",
            "Choose type, palette, and layout",
            "Build the page in /out",
            "Check the page renders",
            "Show the result"
        ]
        let title = "Harbor & Hearth website"
        return DemoScript(
            id: "studio-landing-page",
            title: "Studio: a website for Harbor & Hearth",
            workspaceRoot: "/Users/demo/Studio/harbor-and-hearth",
            steps: [
                .user("Create a one-page website for Harbor & Hearth, a small coffee roastery by the harbour in Genoa. I need a hero, three signature blends with tasting notes, opening hours, and a contact section. Warm and editorial, nothing generic."),
                .reasoning("A single self-contained HTML page fits best: it previews directly in the Artifacts inspector and exports as one file. The web design skill has the layout and type guidance. The palette should come from the brief: roasted browns, harbour blue, warm paper."),
                .taskList(title: title, steps: tasks, completed: 0),
                .tool(name: "load_skill", summary: "Loading skill studio-web-design", seconds: 0.9),
                .taskList(title: title, steps: tasks, completed: 1),
                .assistant("""
                Direction for the page:

                - **Type:** a high-contrast serif for headlines, a quiet sans for body text.
                - **Palette:** espresso `#2B1D16`, crema `#F4EBDD`, harbour blue `#1F4E5F`, and a copper accent.
                - **Layout:** an asymmetric hero, a three-column blend grid, then hours and contact side by side.
                """),
                .taskList(title: title, steps: tasks, completed: 2),
                .tool(name: "vm_exec", summary: "mkdir -p /out", seconds: 0.6),
                .tool(name: "vm_file", summary: "Writing /out/index.html", seconds: 1.6),
                .artifact(path: "index.html", contents: harborAndHearthPage),
                .taskList(title: title, steps: tasks, completed: 3),
                .tool(name: "vm_exec", summary: "Validating /out/index.html", seconds: 1.2),
                .tool(name: "vm_exec", summary: "Rendering a preview with Chromium", seconds: 1.8),
                .tool(name: "vm_view_image", summary: "Looking at the rendered preview", seconds: 1.2),
                .taskList(title: title, steps: tasks, completed: 4),
                .showArtifact(path: "index.html"),
                .taskList(title: title, steps: tasks, completed: tasks.count),
                .assistant("""
                The page is ready and open in the Artifacts inspector.

                - **Hero** with the roastery's line and a call to visit.
                - **Three blends:** Molo, Lanterna, and Caruggi, each with origin and tasting notes.
                - **Hours and contact** side by side, with the address on the harbour.

                It's a single HTML file in `/out`, with no external fonts or scripts, so it works offline. Use **Review & Export** to copy it to your Mac.
                """)
            ],
            domain: .cowork
        )
    }()

    /// Self-contained on purpose: the inspector previews it offline, and a
    /// real Studio page would be written the same way.
    static let harborAndHearthPage = """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Harbor &amp; Hearth — Coffee Roasters, Genoa</title>
    <style>
      :root {
        --espresso: #2B1D16;
        --crema: #F4EBDD;
        --paper: #FBF7F0;
        --harbour: #1F4E5F;
        --copper: #B8693D;
        --ink-soft: #5C4A3F;
        --serif: "Iowan Old Style", "Palatino", "Georgia", serif;
        --sans: -apple-system, "Helvetica Neue", Helvetica, Arial, sans-serif;
      }
      * { box-sizing: border-box; margin: 0; padding: 0; }
      body { background: var(--paper); color: var(--espresso); font-family: var(--sans); line-height: 1.55; }
      a { color: inherit; }
      .wrap { max-width: 1120px; margin: 0 auto; padding: 0 32px; }

      header { display: flex; justify-content: space-between; align-items: center; padding: 28px 0; }
      .mark { font-family: var(--serif); font-size: 22px; letter-spacing: 0.02em; }
      .mark span { color: var(--copper); }
      nav a { margin-left: 28px; font-size: 14px; text-decoration: none; letter-spacing: 0.08em; text-transform: uppercase; color: var(--ink-soft); }

      .hero { display: grid; grid-template-columns: 1.3fr 1fr; gap: 48px; align-items: end; padding: 72px 0 96px; }
      .eyebrow { font-size: 13px; letter-spacing: 0.18em; text-transform: uppercase; color: var(--copper); margin-bottom: 20px; }
      h1 { font-family: var(--serif); font-weight: 400; font-size: clamp(48px, 7vw, 92px); line-height: 0.98; letter-spacing: -0.02em; }
      h1 em { color: var(--harbour); }
      .lede { font-size: 19px; color: var(--ink-soft); max-width: 34ch; margin-bottom: 32px; }
      .button { display: inline-block; background: var(--espresso); color: var(--crema); padding: 14px 26px; border-radius: 999px; text-decoration: none; font-size: 15px; }
      .cup { aspect-ratio: 4 / 5; border-radius: 220px 220px 24px 24px; background:
          radial-gradient(circle at 50% 38%, #6B4430 0 22%, #3A261C 23% 30%, transparent 31%),
          linear-gradient(160deg, var(--harbour), #163A47 70%);
        position: relative; overflow: hidden; }
      .cup::after { content: "Est. 2019 · Porto Antico"; position: absolute; bottom: 22px; left: 0; right: 0; text-align: center;
        color: var(--crema); font-size: 12px; letter-spacing: 0.2em; text-transform: uppercase; opacity: 0.85; }

      section { padding: 88px 0; }
      .rule { border-top: 1px solid rgba(43, 29, 22, 0.15); }
      h2 { font-family: var(--serif); font-weight: 400; font-size: 44px; margin-bottom: 40px; }
      .blends { display: grid; grid-template-columns: repeat(3, 1fr); gap: 28px; }
      .blend { background: var(--crema); border-radius: 18px; padding: 32px; }
      .blend .origin { font-size: 12px; letter-spacing: 0.16em; text-transform: uppercase; color: var(--copper); }
      .blend h3 { font-family: var(--serif); font-weight: 400; font-size: 30px; margin: 10px 0 12px; }
      .blend p { color: var(--ink-soft); font-size: 15px; }
      .notes { margin-top: 20px; display: flex; flex-wrap: wrap; gap: 8px; }
      .notes span { font-size: 12px; padding: 5px 12px; border-radius: 999px; border: 1px solid rgba(43, 29, 22, 0.2); }

      .split { display: grid; grid-template-columns: 1fr 1fr; gap: 48px; }
      .hours { background: var(--espresso); color: var(--crema); border-radius: 18px; padding: 40px; }
      .hours h2 { color: var(--crema); font-size: 34px; margin-bottom: 24px; }
      .hours dl { display: grid; grid-template-columns: 1fr auto; row-gap: 14px; font-size: 16px; }
      .hours dt { opacity: 0.75; }
      .contact { padding: 40px 0; }
      .contact h2 { font-size: 34px; margin-bottom: 24px; }
      .contact p { font-size: 17px; color: var(--ink-soft); margin-bottom: 10px; }

      footer { padding: 36px 0 48px; font-size: 13px; color: var(--ink-soft); display: flex; justify-content: space-between; }

      @media (max-width: 820px) {
        .hero, .split { grid-template-columns: 1fr; }
        .blends { grid-template-columns: 1fr; }
        nav { display: none; }
      }
    </style>
    </head>
    <body>
    <div class="wrap">
      <header>
        <div class="mark">Harbor <span>&amp;</span> Hearth</div>
        <nav><a href="#blends">Blends</a><a href="#visit">Visit</a><a href="#contact">Contact</a></nav>
      </header>

      <div class="hero">
        <div>
          <p class="eyebrow">Small-batch roasters · Genoa</p>
          <h1>Roasted where the <em>sea</em> meets the city.</h1>
        </div>
        <div>
          <p class="lede">We roast twice a week in a former net loft on the old harbour, and pour every cup ourselves.</p>
          <a class="button" href="#visit">Come by for a cup</a>
        </div>
      </div>
    </div>

    <div class="wrap"><div class="cup" role="img" aria-label="An illustrated cup of coffee"></div></div>

    <section id="blends">
      <div class="wrap">
        <h2>Three signature blends</h2>
        <div class="blends">
          <article class="blend">
            <div class="origin">Brazil · Ethiopia</div>
            <h3>Molo</h3>
            <p>Our everyday espresso: round, sweet, and generous with milk.</p>
            <div class="notes"><span>Hazelnut</span><span>Cocoa</span><span>Brown sugar</span></div>
          </article>
          <article class="blend">
            <div class="origin">Colombia</div>
            <h3>Lanterna</h3>
            <p>Named after the lighthouse. Bright and clear, made for filter.</p>
            <div class="notes"><span>Red apple</span><span>Honey</span><span>Orange zest</span></div>
          </article>
          <article class="blend">
            <div class="origin">Guatemala · Sumatra</div>
            <h3>Caruggi</h3>
            <p>Dark and winding like the old town's alleys. Best as a ristretto.</p>
            <div class="notes"><span>Dark chocolate</span><span>Molasses</span><span>Cedar</span></div>
          </article>
        </div>
      </div>
    </section>

    <section id="visit" class="rule">
      <div class="wrap split">
        <div class="hours">
          <h2>Opening hours</h2>
          <dl>
            <dt>Monday – Friday</dt><dd>7:30 – 18:00</dd>
            <dt>Saturday</dt><dd>8:30 – 19:00</dd>
            <dt>Sunday</dt><dd>9:00 – 14:00</dd>
            <dt>Roasting days</dt><dd>Tue · Fri</dd>
          </dl>
        </div>
        <div class="contact" id="contact">
          <h2>Find us</h2>
          <p>Calata Molo Vecchio 12, 16128 Genoa</p>
          <p>hello@harborandhearth.example</p>
          <p>+39 010 000 0000</p>
          <p>Wholesale and cafés: ask us about a tasting at the roastery.</p>
        </div>
      </div>
    </section>

    <div class="wrap">
      <footer><span>© Harbor &amp; Hearth Coffee Roasters</span><span>Roasted in Genoa</span></footer>
    </div>
    </body>
    </html>
    """
}
