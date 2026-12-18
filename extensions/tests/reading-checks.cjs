const assert = require("node:assert/strict");
const path = require("node:path");

module.exports = async function checkReading(page, popupFor, evidence, realApp, readRequests) {
  const note = "[data-patter-owned=translation]";
  await page.emulateMedia({colorScheme:"light"});
  await page.setViewportSize({width:960,height:920});
  const popup = await popupFor(page);
  const originalIntro = await page.locator("#intro").textContent();
  await popup.locator("[data-mode=bilingual]").click();
  const waitForNote = async selector => {
    const block = page.locator(selector);
    await block.scrollIntoViewIfNeeded();
    await block.locator(note).first().waitFor({timeout:45000});
  };
  for (const selector of ["#title","#intro","#plain","#parent","#child","th","td","#quote","#role","#rtl","#linebreak","figcaption","#flex","#clamp"]) {
    await waitForNote(selector === "th" || selector === "td" ? selector + ":first-of-type" : selector);
  }
  assert.equal(await page.locator("#later " + note).count(),0,"distant text waits for scrolling");
  assert.equal(await page.locator("header " + note).count(),0);
  await waitForNote("#literal");
  await waitForNote("#fallback");
  assert.equal(await page.locator("#literal " + note + " kbd").textContent(),"Enter");
  assert.equal(await page.locator("#literal " + note + " code").textContent(),"fixture-secret-code");
  assert.equal(await page.locator("#fallback " + note + " code").textContent(),"fixture-secret-constant");
  assert.equal(await page.locator("#scope " + note).filter({hasText:/fixture-secret-(?!code|constant)/}).count(),0);
  const requests = realApp ? [] : readRequests();
  if (!realApp) {
    assert.ok(!requests.some(text=>text.includes("fixture-secret")));
    assert.equal(await page.locator("#literal " + note).textContent(),"检查 fixture-secret-code 时按 Enter。");
    assert.ok(!(await page.locator("#fallback " + note).textContent()).includes("丢失占位符"));
    for (const text of ["The library opens on Friday.","Everyone is welcome.","Come inside.\nChoose a book."]) {
      assert.ok(requests.includes(text),"source text boundaries: " + text);
    }
  }
  await page.locator("#reveal").evaluate(node=>node.classList.remove("concealed"));
  await waitForNote("#reveal");
  await page.locator("#reveal").evaluate(node=>node.classList.add("concealed"));
  await page.locator("#reveal " + note).waitFor({state:"detached"});
  await waitForNote("#later");
  for (const [scheme,width] of [["light",960],["dark",960],["light",360],["dark",360]]) {
    await page.setViewportSize({width,height:920});
    await page.emulateMedia({colorScheme:scheme});
    await page.evaluate(()=>window.scrollTo(0,0));
    await waitForNote("#title");
    await page.locator("#hours " + note).waitFor({timeout:45000});
    const layout = await page.evaluate(note=>{
      function rectForText(node) {
        const range = new Range();
        range.selectNodeContents(node);
        return range.getBoundingClientRect();
      }
      const source = document.querySelector("#title span").firstChild;
      const title = document.querySelector("#title " + note);
      const intro = document.querySelector("#intro"), translation = intro.querySelector(note);
      const parent = document.querySelector("#parent > " + note);
      const hours = document.querySelector("#hours");
      return {
        titleBelow: title.getBoundingClientRect().top >= rectForText(source).bottom - 2,
        introBelow: translation.getBoundingClientRect().top >= rectForText(intro.firstChild).bottom - 2,
        gridBelow: hours.querySelector(note).getBoundingClientRect().top >= rectForText(hours.firstChild).bottom - 2,
        parentBeforeChildren: parent.nextElementSibling?.localName === "ul",
        wrap: document.documentElement.scrollWidth <= innerWidth,
        color: getComputedStyle(translation).color, sourceColor: getComputedStyle(intro).color,
        opacity: getComputedStyle(translation).opacity, language: translation.lang,
        link: intro.querySelector("a").getAttribute("href")
      };
    },note);
    for (const key of ["titleBelow","introBelow","gridBelow","parentBeforeChildren","wrap"]) {
      assert.ok(layout[key],key + " at " + width + " in " + scheme);
    }
    assert.equal(layout.color,layout.sourceColor); assert.equal(layout.opacity,"1");
    assert.equal(layout.language,"zh"); assert.equal(layout.link,"#hours");
    if (evidence) await page.screenshot({path:path.join(evidence,`reading-${scheme}-${width}.png`)});
  }
  for (const id of ["#flex","#clamp"]) {
    await page.locator(id).scrollIntoViewIfNeeded();
    assert.ok(await page.locator(id).evaluate((block,note)=>{
      const range = new Range();
      range.selectNodeContents(block.firstChild);
      const rect = block.querySelector(note).getBoundingClientRect();
      return rect.top >= range.getBoundingClientRect().bottom - 2 && rect.bottom <= block.getBoundingClientRect().bottom + 1;
    },note), id + " translation fits its card");
  }
  if (!realApp) {
    await page.locator("#long").evaluate(node=>{ node.style.whiteSpace="nowrap"; node.textContent="Test wrapping."; });
    await waitForNote("#long");
    assert.ok(await page.locator("#long " + note).evaluate(node=>
      node.clientHeight > parseFloat(getComputedStyle(node).lineHeight) && document.documentElement.scrollWidth <= innerWidth));
    const supplementary = "A" + "𠮷".repeat(840);
    await page.locator("#long").evaluate((node,text)=>{node.style.whiteSpace="normal"; node.textContent=text;},supplementary);
    await waitForNote("#long");
    const chunks = readRequests().filter(text=>text.includes("𠮷"));
    assert.ok(chunks.length > 1 && chunks.every(text=>text.length <= 1100 && text.isWellFormed()));
    assert.equal(chunks.join(""),supplementary);
  }
  // Revoke a block in place, then return it to the page and let the site edit it.
  await page.locator("#plain").evaluate(node=>node.setAttribute("translate","no"));
  await page.locator("#plain " + note).waitFor({state:"detached"});
  await page.locator("#plain").evaluate(node=>node.removeAttribute("translate"));
  await waitForNote("#plain");
  await page.locator("#plain").evaluate(node=>node.querySelector("span").nextSibling.data=" can visit.");
  await popup.locator("[data-mode=original]").click();
  await page.locator(note).first().waitFor({state:"detached"});
  assert.equal(await page.locator("#plain").textContent(),"Everyone can visit.");
  assert.equal(await page.locator("#intro").textContent(),originalIntro);

  await popup.locator("#language").selectOption("Arabic");
  await popup.locator("[data-mode=bilingual]").click();
  await waitForNote("#intro");
  const rtl = await page.locator("#intro " + note).evaluate(node=>[node.lang,getComputedStyle(node).direction]);
  assert.deepEqual(rtl,["ar","rtl"]);
  if (evidence) {
    await waitForNote("#hours");
    await page.setViewportSize({width:360,height:545});
    await page.evaluate(()=>window.scrollTo(0,0));
    await page.screenshot({path:path.join(evidence,"reading-arabic.png")});
  }
  await popup.locator("[data-mode=original]").click();
  await popup.locator("#language").selectOption("Chinese");
  await page.setViewportSize({width:1280,height:720});
  await page.emulateMedia({colorScheme:"light"});
  console.log("PASS: reading scope, exact inline text, nested lists, flex/grid headings, table, RTL, four theme/viewport combinations, scroll, visibility changes and restoration.");
};
