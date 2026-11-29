---
name: print
description: Use when a person asks for the glossary, the data dictionary or an SOP for a routine as a PDF, or asks to print any document or a deck. The agent writes the glossary or data dictionary from OKB's current rows, or an SOP from the routine's version in force, as an A4 page in the agent folder with the knowledge-base plugin's `draw_reference` or `draw_sop` tool. It writes any other document, such as a report, as a page itself. It prints the page with the knowledge-base plugin's `print_pdf` tool, to an A4 PDF or a deck's 16:9 slides, and checks the PDF before giving it.
---

# Printing to PDF

A document becomes a PDF in two steps. First it is written as an HTML page in the agent folder, laid out for A4 paper. Then the knowledge-base plugin's `print_pdf` tool prints that page to a new PDF beside it, with Google Chrome, Chromium or Microsoft Edge.

- The glossary and the data dictionary are written by the `draw_reference` tool, from the rows `okb_get_reference` returns, as section 1 says.
- An SOP, a standard operating procedure, for one routine is written by the `draw_sop` tool, from the routine's version in force, as section 2 says.
- Any other document, such as a proposal or a roadmap, is written by the agent as a page, as section 3 says.
- An executive report is written in Markdown, and the knowledge-base plugin's `report_page` tool makes its page, as the bigpuffin-project plugin's `report` skill says. Its deck is a page of slides, which `print_pdf` prints with `size` `slide`.

The scripts beside this skill do the work, with Python 3.

- `reference_page.py` writes the glossary or the data dictionary page, for `draw_reference`.
- `sop_page.py` writes the SOP page, for `draw_sop`.
- `a4.py` holds the A4 page style both pages use, and puts the business's brand in.
- `print_pdf.py` prints a page to a PDF, for `print_pdf`. It finds the browser as the board skill's `page_check.py` does. `pdf_text.py` reads the printed PDF's text, for its Markdown findings.
- `report_page.py` makes an executive report's page from its Markdown, for `report_page`, with `md_page.py` and the style in `report.css`. `report.css` also styles the report's graphics: the status strip, the flow, the timeline and the red and amber markers.
- `deck.css` is a deck's style: the slide frame, and the report's graphics at slide size. `embed_pictures` with `style` `deck` puts it in the deck's page, so the agent writes the page without it.

A page and a deck take the business's brand, where OKB holds it, as "The business's brand" below says.

`print_pdf`:

- reads the page directly inside the agent folder, and writes the PDF as a new file there;
- opens the page where it is, so a picture beside it prints in place;
- refuses a page that loads a file from anywhere but beside it, or a missing file, and writes nothing;
- refuses a picture file that is not a PNG, JPEG, GIF or WebP picture, and writes nothing;
- refuses a print at any size but A4, portrait or landscape, and writes nothing;
- with `size` `slide`, prints a deck: each `<section class="slide">` is one 16:9 page. It refuses a deck whose pages are not 16:9, or whose page count is not its slides', and writes nothing;
- refuses a print that holds fewer pictures than the PNG, JPEG, GIF and WebP files the page names, and writes nothing;
- returns the PDF's path, its size, its page count, its paper and the pictures it holds;
- gives a finding in `markdown_findings` for each Markdown mark in the printed text, with its page and line. The marks are a heading's "#", "**", a backtick, a line starting "- " and "[text](address)". The check reads the document's prose. Code, in a mono font, is kept apart, and a line starting "- " counts where it starts a block. Where it cannot read a PDF, `markdown_findings` is `null`, and the PDF is checked by eye.

A page holds its pictures with the knowledge-base plugin's `embed_pictures` tool. It writes a new page with each picture beside the page inside it. The new page is one file, and shows its pictures wherever it is opened. `report_page` puts a report's pictures inside its page itself. `print_pdf` prints a page with its pictures inside it, and lists each by its file's name.

The agent, such as the assistant, `@assistant:assistant`, runs the scripts through the knowledge-base plugin's tools. Each tool writes new files directly inside the agent folder, and never replaces a file. The tools need Python 3, as the graph skill sets out.

## The business's brand

The business's brand is its logo, colours and fonts. OKB keeps it as one `model` record in General, titled `Brand`, with `model_kind` `observed_current`. `draw_reference`, `draw_sop`, `report_page` and `embed_pictures` with `style` `deck` read it each time, as the signed-in person. A new version of the record changes the next page. With no `Brand` record, no grant to read models in General, or no one signed in, the page is plain. Each tool's answer gives `look`: `brand` or `plain`.

A page takes the brand's light palette, its fonts and its logo above the title. A deck takes the same, with the logo on the title slide and at the start of each slide's foot.

The knowledge-base plugin's `styles/` folder holds the stylesheets. `tokens.css` names each colour and typeface once, as a custom property starting `--brand-`, with Big Puffin's own values. `page-brand.css`, `report-brand.css` and `deck-brand.css` style a page, a report and a deck from those properties alone. `card-brand.css` styles the cards of Big Puffin's connector. The tools set the properties from the brand record, after the page's own style, so the templates hold neutral values.

The record's `graph` holds one node, `id` `brand`, `type` `brand`, `label` the business's name. Its `attributes` hold:

- `palette`: `light` and `dark`, each with `ink`, the text; `paper`, the page; `muted`, secondary text; `rule`, borders; `accent`, the logo's own colour; and `accent_text`, the accent deepened until it reads on `paper` at 4.5 to 1. Each is `#` and six hex digits.
- `fonts`: `heading` and `body`, each with `family`, `source`, `google` or `system`, and `fallback`, such as `Georgia, serif`.
- `logo`: `bucket` `general`, `path`, the logo's file in General, `alt`, the business's name, and `data_address`, a PNG, JPEG, GIF or WebP copy at most 200 pixels across, as `data:image/png;base64,...`. Its `dark` is the logo for dark mode. It is needed only when the logo's text is dark, since black text barely shows on a card in dark mode. It holds `path`, `brand/logo-dark.png` in General, and `data_address`, by the same rules. A card in dark mode shows it in place of the logo. A card in light mode, a printed page and a deck show the logo. Without a logo, `dark` is left out.

The record is saved as any other, with the records skill, once the person approves it. A value that is not a colour, a font's name or a picture's data address is left out.

## Choose the mode

The person chooses the mode.

- **Human only:** the person follows the Person lines below, without the agent. They do each step with a text editor, the `bigpuffin` command and a PDF reader.
- **AI guided:** the person asks the agent to guide them. Before each step, the agent says what the step does and shows the Person line. It follows its own line with the person watching, or asks the person to follow theirs. It stops for the person's approval at the end of each stage.
- **Human directed:** the person tells the agent what to do. The agent follows its lines for each step the person directs.

Each step below gives a **Person** line and an **Agent** line.

With the agent, the person's own instruction replaces a rule of this skill, such as the page's style. The agent names the rule once and does as told. A refusal from OKB or a tool still stands, and the agent gives it to the person with what they can do instead.

## 1. Print the glossary or the data dictionary

The glossary lists the business's terms, its classes and its relationships, each with its meaning and other names; a relationship also names its two classes. The data dictionary lists each record kind with its class and meaning, and each field with its type, whether it is required, the glossary term it holds and the systems it comes from. Each is printed from the current rows in the `reference` scope, at the time it is read.

- **Responsible:** the agent, for the person who asked. The person must be able to read the `reference` scope.

1. **Agree the file names:** the reference file, such as `glossary.json`, the page, such as `glossary.html`, and the PDF, such as `glossary.pdf`. Each is a new file directly inside the agent folder. When a name is taken, add the next number to it.
   - **Person:** names the three files.
   - **The agent:** proposes the names, and waits for the person's agreement.
2. **Read the rows into a file.**
   - **Person:** runs `bigpuffin okb_get_reference p_part=glossary result_file=glossary.json` in the agent folder, or `p_part=dictionary` for the data dictionary.
   - **The agent:** calls `okb_get_reference` with `p_part` `glossary` or `dictionary`, and `result_file` set to the reference file's full path.
3. **Write the page.**
   - **Person:** runs `bigpuffin draw_reference reference_file=glossary.json page_file=glossary.html`.
   - **The agent:** calls `draw_reference` with `reference_file` and `page_file`, as full paths. The result gives the counts, such as terms, classes and relationships, or record kinds and fields.
4. **Check the outline and the picture.** The outline lists each class, relationship and term, or each record kind and its fields. An empty glossary or dictionary is a finding: it says the glossary holds no terms yet, or the dictionary no record kinds yet.
   - **Person:** reads `glossary.outline.md` and the picture `glossary.png`.
   - **The agent:** checks the page as the board skill's "Check the page before giving it" says. With an empty glossary or dictionary, it tells the person, and prints only if they still want it.
5. **Print the page.**
   - **Person:** runs `bigpuffin print_pdf page_file=<full path>/glossary.html pdf_file=<full path>/glossary.pdf`.
   - **The agent:** calls `print_pdf` with `page_file` and `pdf_file`, as full paths.
6. **Check the PDF and give it,** as section 4 says. The PDF's paper is A4, and its page count is in the result.
- **Evidence:** the reference file, the page's counts and findings, and the PDF's path, page count and paper.

**AI guided:** the agent gives the person the counts and the outline before printing, and waits for their approval.

## 2. Print an SOP for one routine

An SOP is printed from the routine's version in force, as the records skill's "The routine in force" sets it out. Its first page names that version and the approval that put it in force. It holds the routine's purpose and its trigger. For each of its states it gives who does it, what they do, the tool, the checks and its run attributes. Then come the handovers, the exceptions, the drawn state machine, and the glossary terms it uses.

- **Responsible:** the agent, for the person who asked. The person must be able to read the routine's model and its decisions, and the `reference` scope.

1. **Find the version in force.**
   - **Person:** names the routine. Without the agent, they find the model with `bigpuffin okb_find_records p_kind=model p_title="<words of the routine's name>"`, then run `bigpuffin okb_routine_in_force p_model=<model record id> p_routine="<routine id or name>" result_file=<routine>-in-force.json`.
   - **The agent:** finds the model as records section 2 says, and calls `okb_routine_in_force` with `p_model`, `p_routine` and `result_file` set to a new file in the agent folder. When it names no routine, no version is in force, and the agent says so and prints nothing. When it names more than one, the agent asks which one.
2. **Read the version in force into a file.**
   - **Person:** runs `bigpuffin okb_get_record p_record_id=<model record id> p_cutoff=<its change_no> result_file=<routine>-model.json`.
   - **The agent:** calls `okb_get_record` with `p_record_id`, the routine's `change_no` as `p_cutoff`, and `result_file` set to a new file in the agent folder.
3. **Read the glossary into a file.**
   - **Person:** runs `bigpuffin okb_get_reference p_part=glossary result_file=glossary.json`.
   - **The agent:** calls `okb_get_reference` with `p_part` `glossary` and `result_file` set to a new file.
4. **Draw the state machine.** `draw_state_machine` writes the routine's state machine page and, beside it, its picture `<name>.png`. The SOP shows that picture.
   - **Person:** runs `bigpuffin draw_state_machine record_file=<routine>-model.json page_file=<routine>-machine.html`.
   - **The agent:** calls `draw_state_machine` with the model file and a new `page_file`, as the graph skill's section 3 says. It checks that the result's `picture_file` is there. With no picture, it tells the person that Google Chrome, Chromium or Microsoft Edge is needed, and stops.
5. **Write the SOP page.**
   - **Person:** runs `bigpuffin draw_sop record_file=<routine>-model.json in_force_file=<routine>-in-force.json glossary_file=glossary.json picture_file=<routine>-machine.png page_file=<routine>-sop.html`.
   - **The agent:** calls `draw_sop` with `record_file`, `in_force_file`, `glossary_file`, `picture_file` and a new `page_file`, as full paths.
6. **Check the outline and its findings.** The outline names the version in force and its approval. It lists the purpose, the trigger, and each state with who does it, the tool and the checks. It also lists the handovers, the exceptions, the state machine's picture and the terms the SOP uses. Its findings are:
   - a start or step state with no one named as doing it;
   - a state the model says nothing of, with no description of what is done;
   - a routine with no start state, so the SOP names no trigger.
   - **Person:** reads `<routine>-sop.outline.md`, with its findings at the end, and the picture `<routine>-sop.png`.
   - **The agent:** checks the page as the board skill's "Check the page before giving it" says. It gives the person each finding. A finding in the model is put right in a new version of the model. It prints as the SOP once the routine's owner approves it.
7. **Print the page.**
   - **Person:** runs `bigpuffin print_pdf page_file=<full path>/<routine>-sop.html pdf_file=<full path>/<routine>-sop.pdf`.
   - **The agent:** calls `print_pdf` with `page_file` and `pdf_file`, as full paths.
8. **Check the PDF and give it,** as section 4 says. The result's `pictures` holds the state machine's picture.
- **Evidence:** the approval's `record_id` and `version_id`, and the version in force's `version_id`. Then the model and glossary files, the state machine page and its picture, and the SOP's outline and findings. Then the PDF's path, page count, paper and pictures.

**AI guided:** before drawing, the agent gives the person the routine, its version in force and its approval, and waits for their approval. It gives the outline and findings before printing, and waits again.

Refusals from `draw_sop`:

- "no version of the routine is in force": no approval of the routine supports a version. The routine's owner approves one with the approve skill.
- "the in-force file names … routines": call `okb_routine_in_force` again with `p_routine` for the one to print.
- "the model file holds version …, not …, the version in force": read the version in force with `okb_get_record` and its `change_no` as `p_cutoff`.
- "the model version holds no routine …": the in-force file is for another model. Read both for the same model.
- "the model has no states: it is not a routine model": the model is not a routine model. Name the routine's model.
- "the glossary file is not okb_get_reference's result for the glossary": read the glossary with `p_part` `glossary`.
- "picture_file must be the .png draw_state_machine wrote": give the `.png` beside the state machine page.

## 3. Print any other document

- **Responsible:** the agent, for the person who asked.

1. **Agree the file names:** the page, such as `order-routine-report.html`, and the PDF, such as `order-routine-report.pdf`. Each is a new file directly inside the agent folder. When a name is taken, add the next number to it.
   - **Person:** names the page and the PDF.
   - **The agent:** proposes both names, and waits for the person's agreement.
2. **Write the page** from the page below. Put the document's text in `<main>`. Keep the wording of a document the person already has, such as a Markdown file, word for word. Give each picture by its file name alone, such as `<img src="booking-and-preparation-v2.png" alt="…">`. Each picture is a file directly inside the agent folder. A drawn page is shown by its picture, `<name>.png`, which the drawing tools write.
   - **Person:** writes the page in a text editor, in the agent folder.
   - **The agent:** writes the page with `Write`.
3. **Print the page.**
   - **Person:** runs `bigpuffin print_pdf page_file=<full path>.html pdf_file=<full path>.pdf`.
   - **The agent:** calls `print_pdf` with `page_file` and `pdf_file`, as full paths.
4. **Check the PDF and give it,** as section 4 says.

**AI guided:** the agent gives the person the page's text before printing, and waits for their approval.

Start each page from this one. Change the title, and the text in `<main>`.

```html
<!doctype html>
<html lang="en-GB">
<head>
<meta charset="utf-8">
<title>Booking and preparation: report</title>
<style>
  @page {
    size: A4;
    margin: 20mm 18mm 22mm;
    @bottom-center { content: counter(page) " of " counter(pages); font: 8pt "Helvetica Neue", Arial, sans-serif; color: #8f8d86; }
  }
  html { font: 10pt/1.5 "Helvetica Neue", Arial, sans-serif; color: #313131; }
  body { margin: 0; }
  h1 { font-size: 18pt; font-weight: 600; line-height: 1.2; margin: 0 0 6mm; }
  h2 { font-size: 12pt; font-weight: 600; line-height: 1.3; margin: 8mm 0 3mm; }
  h3 { font-size: 10.5pt; font-weight: 600; line-height: 1.3; margin: 5mm 0 2mm; }
  h1, h2, h3 { break-after: avoid; }
  strong, b { font-weight: 600; }
  code, pre { font-family: "IBM Plex Mono", ui-monospace, Menlo, monospace; font-size: 0.9em; }
  p, li { orphans: 3; widows: 3; }
  blockquote { margin: 4mm 0; padding: 2mm 5mm; border-left: 0.5pt solid rgba(31,30,29,.24); color: #5f5e5a; }
  table { width: 100%; border-collapse: collapse; font-size: 9pt; margin: 3mm 0; }
  th, td { border: 0.5pt solid rgba(31,30,29,.24); padding: 1.5mm 2mm; text-align: left; vertical-align: top; }
  th { background: #f0eee6; font-weight: 600; }
  tr, figure, blockquote { break-inside: avoid; }
  figure { margin: 4mm 0; }
  figure img { display: block; max-width: 100%; max-height: 220mm; margin: 0 auto; }
  figcaption { font-size: 8.5pt; color: #5f5e5a; margin-top: 2mm; }
  .page-break { break-before: page; }
  @media print { th { -webkit-print-color-adjust: exact; print-color-adjust: exact; } }
</style>
</head>
<body>
<main>
  <h1>Booking and preparation: report</h1>
  <p><strong>To:</strong> the operations manager<br><strong>From:</strong> the account manager</p>
  <h2>1. Purpose</h2>
  <p>…</p>
  <figure>
    <img src="booking-and-preparation-v2.png" alt="Current state: taking and preparing an order">
    <figcaption>Figure 1: Current state: taking and preparing an order</figcaption>
  </figure>
</main>
</body>
</html>
```

- Keep `@page { size: A4; }`. For a wide table or drawing, use `size: A4 landscape;`.
- Let the text flow from page to page. Give a section `class="page-break"` to start it on a new page.
- Number the pages with the `@bottom-center` box.
- Keep each table, picture and quotation whole on one page with `break-inside: avoid`, as the page does. A table longer than a page breaks between its rows.
- Give each tinted cell or band `print-color-adjust: exact` under `@media print`. The browser prints it white otherwise.
- Give each picture a caption in `<figcaption>`, and the same text in its `alt`.

## 4. Check the PDF before giving it

1. **Read the PDF.**
   - **Person:** opens the PDF in a PDF reader.
   - **The agent:** reads it with `read_file`, which gives the PDF's text, page by page.
2. **Check the pages and the paper.** The result's `paper` is A4, portrait or landscape, or a deck's 16:9 slide, and its page count matches the PDF.
   - **Person:** reads the page count and the paper in the result of `bigpuffin print_pdf`.
   - **The agent:** checks the result's page count and paper.
3. **Check the sections.** Every heading and section of the document is there, in order, with its wording.
   - **Person:** reads each heading against the document.
   - **The agent:** checks each heading against the page's text.
4. **Clear the Markdown findings.** Each finding in `print_pdf`'s `markdown_findings` is a Markdown mark on the printed page. Put each one right in the page, and print a new PDF, until there is none.
   - **Person:** reads `markdown_findings` in the result of `bigpuffin print_pdf`.
   - **The agent:** reads `markdown_findings` in the result of `print_pdf`.
5. **Check the pictures.** `print_pdf`'s `pictures` names each picture the document shows, such as an SOP's state machine.
   - **Person:** reads the `pictures` list in the result of `bigpuffin print_pdf`, and finds each picture in the PDF.
   - **The agent:** checks the `pictures` list against the page's pictures.
6. **Give the result:** the PDF's path, its page count and the pictures it holds.
   - **Person:** notes the PDF's path, its page count and its pictures.
   - **The agent:** tells the person the PDF's path, its page count and the pictures it holds.

On a refusal from `print_pdf`, put the page right and print it again.

- "is not a file directly beside the page": a picture is given with a folder. Ask the person to move the picture directly into the agent folder, and give its name alone.
- "is not a PNG, JPEG, GIF or WebP picture" or "pictures the page names": a picture file is empty or damaged. Draw it again, or ask the person for a good copy.
- "not A4": put `@page { size: A4; }` back in the page's style.
- "not 16:9": put `deck.css` back in the deck's style, and print with `size` `slide`.
- "pages for its … slides": a slide's content runs past its 16:9 page. Cut its lines, or scale its figure down, and print again.

**AI guided:** the agent gives the person the result of each check, and waits for their approval before the PDF goes out.
