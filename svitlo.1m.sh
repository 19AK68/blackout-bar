#!/usr/bin/python3
"""SwiftBar: таймер світла за адресою в Києві (дані Ясно)."""
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

API = "https://app.yasno.ua/api/blackout-service/public/shutdowns"
URL = API + "/regions/25/dsos/902/planned-outages"
KYIV_IDS = {"regionId": 25, "dsoId": 902}
SCRIPT = os.path.abspath(__file__)
CONF = os.path.join(os.path.dirname(SCRIPT), "svitlo.conf")
KYIV = ZoneInfo("Europe/Kyiv")
LIGHT = {"NotPlanned": True, "Definite": False}
APPLIES, WAITING = "ScheduleApplies", "WaitingForSchedule"


def fetch(url=URL, **params):
    cmd = ["/usr/bin/curl", "-fsS", "-m", "15", "-G", url]
    for k, v in params.items():
        cmd += ["--data-urlencode", f"{k}={v}"]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        err = r.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError("Ясно не відповідає: " + (err or f"curl {r.returncode}"))
    try:
        return json.loads(r.stdout)
    except ValueError:
        raise RuntimeError("Ясно не відповідає: замість JSON прийшло щось інше")


def day_slots(group, day):
    """Слоти за датою, а не за ключем: опівночі API може ще віддавати вчорашній today."""
    for key in ("today", "tomorrow"):
        d = group.get(key) or {}
        if (d.get("date") or "")[:10] == day.isoformat():
            if d.get("status") != APPLIES:
                return [], str(d.get("status"))
            slots = sorted(d.get("slots") or [], key=lambda s: s["start"])
            return slots, APPLIES
    return [], WAITING


def manual_active(manual, slots, now, midnight):
    """Чи діє ще ручна позначка (стан, коли поставлено, коли графік мав її наздогнати).
    Вона гасне назавжди, щойно графік після неї хоч раз дійшов до того самого стану."""
    state, at, until = manual
    at = datetime.fromtimestamp(at, KYIV)
    if at.date() == now.date():
        start = at.hour * 60 + at.minute
    elif at.date() == now.date() - timedelta(days=1):
        # Вчорашніх слотів уже нема, тож зважаємо на збережений час.
        if until and until <= midnight.timestamp():
            return False
        start = 0
    else:
        return False
    minute = now.hour * 60 + now.minute
    return not any(l == state and a <= minute and b > start for a, b, l in slots)


def render(data, now, group, manual=None):
    """Повертає (текст у рядку меню, чи є світло, рядок випадного меню,
    стан за графіком, чи діє ручна позначка, коли графік сам змінить стан)."""
    if group not in data:
        raise RuntimeError(f"У відповіді Ясно нема групи {group}")
    now = now.replace(second=0, microsecond=0)
    midnight = now.replace(hour=0, minute=0)
    today, status = day_slots(data[group], now.date())
    tomorrow, tomorrow_status = day_slots(data[group], now.date() + timedelta(days=1))
    if status not in (APPLIES, WAITING):
        raise RuntimeError(status)
    if not today:
        raise RuntimeError("Графіка на сьогодні нема")

    # Дві доби поспіль на одній шкалі хвилин від сьогоднішньої півночі.
    slots = [(s["start"], s["end"], LIGHT.get(s["type"])) for s in today]
    slots += [(s["start"] + 1440, s["end"] + 1440, LIGHT.get(s["type"])) for s in tomorrow]
    minute = now.hour * 60 + now.minute
    light = next((l for a, b, l in slots if a <= minute < b), None)
    if light is None:
        raise RuntimeError("У графіку Ясно нема даних на цей час")

    planned = light
    active = bool(manual) and manual_active(manual, slots, now, midnight)
    # Коли за графіком настане протилежний стан: доти й діє ручна позначка.
    catch_up = next((a for a, b, l in slots if a > minute and l == (not planned)), None)
    until = catch_up and int((midnight + timedelta(minutes=catch_up)).timestamp())
    info = (planned, active, until)
    if active:
        light = not planned
        if catch_up is None:
            state = "Світло є" if light else "Світла нема"
            return ("—", light,
                    f"{state}, коли перемкнуть, з графіка ще не видно", *info)
        slots = [(a, b, light if a < catch_up else l) for a, b, l in slots]

    # Сусідні слоти з тим самим станом (зокрема через північ) склеюємо.
    end, switch = minute, None
    for a, b, l in slots:
        if b <= minute:
            continue
        if a > end:
            break
        if l != light:
            switch = a if l is not None else None
            break
        end = b

    state = "Світло є" if light else "Світла нема"
    if switch is None:
        if end == 1440 and tomorrow_status not in (APPLIES, WAITING):
            raise RuntimeError(tomorrow_status)
        if end == 1440 and not tomorrow:
            return "—", light, f"{state} до кінця доби, графіка на завтра ще нема", *info
        if end == 2880:
            return "—", light, f"{state} до кінця завтрашньої доби, далі графіка ще нема", *info
        return "—", light, f"{state}, коли перемкнуть, з графіка не видно", *info

    at = midnight + timedelta(minutes=switch)
    left = round((at.timestamp() - now.timestamp()) / 60)
    left = f"{left // 60}:{left % 60:02d}"
    verb = "вимкнуть" if light else "увімкнуть"
    return left, light, f"{state} ще {left}, {verb} о {at:%H:%M}", *info


# --- Адреса ---

STREET_TYPES = {
    "вул": "вул", "вулиця": "вул", "бул": "бул", "бульв": "бул", "бульвар": "бул",
    "просп": "просп", "пр": "просп", "проспект": "просп", "пров": "пров",
    "провулок": "пров", "пл": "пл", "площа": "пл",
}
LATIN = str.maketrans("ABCEHIKMOPTX", "АВСЕНІКМОРТХ")


def read_conf():
    try:
        with open(CONF, encoding="utf-8") as f:
            return dict(line.rstrip("\n").split("=", 1) for line in f if "=" in line)
    except FileNotFoundError:
        return {}


def write_conf(conf):
    with open(CONF, "w", encoding="utf-8") as f:
        f.writelines(f"{k}={v}\n" for k, v in conf.items())


def load_conf():
    """Повертає (адреса, група) або None, якщо групи ще нема. Адреса може бути порожня."""
    conf = read_conf()
    if conf.get("group"):
        return conf.get("address", ""), conf["group"]
    return None


def save_conf(address, group):
    """Нова адреса скидає і ручну позначку: вона стосувалася старої."""
    write_conf({"address": address, "group": group})


def load_manual():
    m = re.match(r"(on|off) (\d+) (\d+)$", read_conf().get("manual", ""))
    return (m.group(1) == "on", int(m.group(2)), int(m.group(3))) if m else None


def set_manual(state, until="0"):
    """state: on / off, або schedule, щоб повернутися до графіка."""
    conf = read_conf()
    conf.pop("manual", None)
    if state != "schedule":
        conf["manual"] = f"{state} {int(datetime.now().timestamp())} {int(until)}"
    write_conf(conf)


def osa(script, *args, lang="AppleScript"):
    """Запускає osascript; None, якщо натиснули «Скасувати»."""
    r = subprocess.run(["/usr/bin/osascript", "-l", lang, "-e", script, *args],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        return None
    return r.stdout.decode("utf-8", "replace").rstrip("\n")


# Вікно на AppKit. argv: заголовок, пояснення, кнопка[, текст у полі, помилка].
# Без двох останніх аргументів поля вводу нема, лише повідомлення.
WINDOW = """
ObjC.import('AppKit');
function run(argv) {
  const [title, info, button, text, error] = argv;
  const input = text !== undefined;
  const yellow = $.NSColor.colorWithSRGBRedGreenBlueAlpha(0.902, 0.722, 0, 1);
  const app = $.NSApplication.sharedApplication;
  app.setActivationPolicy(1);

  // Без меню «Правка» в полі не працюють Cmd+V, Cmd+C, Cmd+X і Cmd+A.
  const bar = $.NSMenu.alloc.init, holder = $.NSMenuItem.alloc.init, edit = $.NSMenu.alloc.init;
  [['Cut', 'cut:', 'x'], ['Copy', 'copy:', 'c'], ['Paste', 'paste:', 'v'], ['All', 'selectAll:', 'a']]
    .forEach(([t, sel, key]) => edit.addItemWithTitleActionKeyEquivalent(t, sel, key));
  holder.submenu = edit;
  bar.addItem(holder);
  app.mainMenu = bar;

  const alert = $.NSAlert.alloc.init;
  alert.messageText = title;
  alert.informativeText = info;
  alert.icon = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription('lightbulb.fill', $())
    .imageWithSymbolConfiguration($.NSImageSymbolConfiguration.configurationWithPointSizeWeight(48, 0)
      .configurationByApplyingConfiguration(
        $.NSImageSymbolConfiguration.configurationWithPaletteColors($([yellow]))));
  alert.addButtonWithTitle(button);

  let field;
  if (input) {
    alert.addButtonWithTitle('Скасувати').keyEquivalent = '\\u001b';
    const low = error ? 44 : 0;
    const view = $.NSView.alloc.initWithFrame($.NSMakeRect(0, 0, 320, 46 + low));
    const box = $.NSBox.alloc.initWithFrame($.NSMakeRect(0, low, 320, 46));
    box.boxType = 4;
    box.titlePosition = 0;
    box.contentViewMargins = $.NSMakeSize(0, 0);
    box.fillColor = $.NSColor.whiteColor;
    box.borderColor = yellow;
    box.borderWidth = 3;
    box.cornerRadius = 10;
    view.addSubview(box);
    field = $.NSTextField.alloc.initWithFrame($.NSMakeRect(12, low + 9, 296, 28));
    field.bordered = false;
    field.drawsBackground = false;
    field.focusRingType = 1;
    field.font = $.NSFont.systemFontOfSize(20);
    field.appearance = $.NSAppearance.appearanceNamed('NSAppearanceNameAqua');
    field.textColor = $.NSColor.blackColor;
    const hint = $.NSMutableAttributedString.alloc.init;
    hint.mutableString.setString('Наприклад: Хрещатик 22 або 12.1');
    const all = $.NSMakeRange(0, hint.length);
    hint.addAttributeValueRange('NSColor', $.NSColor.colorWithSRGBRedGreenBlueAlpha(0.68, 0.68, 0.7, 1), all);
    hint.addAttributeValueRange('NSFont', $.NSFont.systemFontOfSize(17), all);
    field.placeholderAttributedString = hint;
    field.cell.usesSingleLineMode = true;
    field.cell.scrollable = true;
    field.stringValue = text;
    view.addSubview(field);
    if (error) {
      const label = $.NSTextField.wrappingLabelWithString(error);
      label.frame = $.NSMakeRect(0, 0, 320, 36);
      label.font = $.NSFont.boldSystemFontOfSize(13);
      label.textColor = $.NSColor.systemRedColor;
      view.addSubview(label);
    }
    alert.accessoryView = view;
    alert.window.initialFirstResponder = field;
  }
  alert.layout;
  alert.window.level = 3;
  app.activateIgnoringOtherApps(true);
  const answer = alert.runModal;
  if (Number(answer) !== 1000) throw new Error('cancelled');
  return input ? field.stringValue.js : '';
}
"""
CHOOSE = """on run argv
activate
set r to choose from list (rest of argv) with title "Світло" with prompt (item 1 of argv) ¬
    OK button name "Вибрати" cancel button name "Скасувати"
if r is false then error number -128
return item 1 of r
end run"""


def choose(prompt, items):
    """Один варіант повертає одразу, з кількох дає вибрати; None, якщо скасували."""
    if len(items) == 1:
        return items[0]
    value = osa(CHOOSE, prompt, *[i["value"] for i in items])
    return next((i for i in items if i["value"] == value), None)


def words(text):
    return re.findall(r"\w+", text.casefold())


def find_streets(text):
    """Ясно шукає лише точний підрядок («Лесі Українки» не знайде «Українки Лесі»),
    тому питаємо кожне слово окремо і лишаємо вулиці, де є всі слова."""
    name = words(text)
    kind = STREET_TYPES.get(name[0]) if len(name) > 1 else None
    if kind:
        name = name[1:]
        if len(name) > 1 and name[0] == "т" and kind == "просп":  # «пр-т»
            name = name[1:]
    found = {}
    for q in [w for w in name if len(w) >= 3] or [" ".join(name)]:
        for s in fetch(API + "/addresses/v2/streets", query=q, **KYIV_IDS):
            if all(w in s["value"].casefold() for w in name):
                found[s["id"]] = s
    streets = list(found.values())
    return [s for s in streets if kind and kind in words(s["value"])] or streets


def norm_house(text):
    return re.sub(r"\s+", "", text).upper().translate(LATIN)


def find_houses(street, house):
    want = norm_house(house)
    query = want.split("ВВОД")[0]
    houses = fetch(API + "/addresses/v2/houses", streetId=street["id"], query=query, **KYIV_IDS)
    exact = [h for h in houses if norm_house(h["value"]) == want]
    # «4» у Ясно може бути записаний лише як «4 ввод 1», «4 ввод 2».
    return exact or [h for h in houses if norm_house(h["value"]).startswith(want + "ВВОД")]


def lookup(text):
    """Шукає адресу і зберігає її з групою; RuntimeError з поясненням, якщо не вийшло."""
    m = re.match(r"(\d{1,2})(?:[.,-](\d))?$", text.strip())
    if m:  # ввели одразу групу: «12.1» або просто «12»
        group = f"{int(m.group(1))}.{m.group(2) or 1}"
        if group not in fetch():
            raise RuntimeError(f"Групи {group} нема в Ясно")
        save_conf("", group)
        osa(WINDOW, f"Твоя група: {group}", "Київ", "Готово", lang="JavaScript")
        return
    m = re.match(r"(.*?[^\W\d].*?)[\s,]+(?:буд(?:инок)?\.?\s*)?"
                 r"(\d\S*(?:\s+[^\W\d])?(?:\s*ввод\s*\d+)?)$", text.strip(), re.I)
    if not m:
        raise RuntimeError("Впиши вулицю і номер будинку або групу")
    street_text, house_text = m.groups()
    streets = find_streets(street_text)
    if not streets:
        raise RuntimeError(f"Вулиці «{street_text}» нема в Ясно")
    street = choose("Вибери вулицю", streets)
    if not street:
        return
    houses = find_houses(street, house_text)
    if not houses:
        raise RuntimeError(f"Будинку {house_text} нема в Ясно ({street['value']})")
    house = choose("Вибери ввід", houses)
    if not house:
        return
    g = fetch(API + "/addresses/v2/group", streetId=street["id"], houseId=house["id"], **KYIV_IDS)
    address, group = f"{street['value']}, {house['value']}", f"{g['group']}.{g['subgroup']}"
    save_conf(address, group)
    osa(WINDOW, f"Твоя група: {group}", address, "Готово", lang="JavaScript")


def set_address():
    """Питає адресу; помилку показує в тому самому вікні, під полем, і питає ще раз."""
    text = error = ""
    while True:
        text = osa(WINDOW, "Введи адресу або групу",
                   "Київ: вулиця і номер будинку. Або одразу група, якщо знаєш її.",
                   "Зберегти", text, error, lang="JavaScript")
        if text is None:
            return
        try:
            lookup(text)
            return
        except RuntimeError as e:
            error = str(e)
        except Exception as e:
            error = f"Незрозуміла відповідь Ясно: {type(e).__name__}: {e}"


# Малює лампочку і час чорним на жовтій підкладці, повертає PNG у base64.
BADGE = """
ObjC.import('AppKit');
function run([text]) {
  const black = $.NSColor.blackColor;
  const label = $.NSMutableAttributedString.alloc.init;
  label.mutableString.setString(text);
  const all = $.NSMakeRange(0, label.length);
  label.addAttributeValueRange('NSColor', black, all);
  label.addAttributeValueRange('NSFont', $.NSFont.monospacedDigitSystemFontOfSizeWeight(13, 0.23), all);
  const bulb = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription('lightbulb.fill', $())
    .imageWithSymbolConfiguration($.NSImageSymbolConfiguration.configurationWithPointSizeWeight(12, 0)
      .configurationByApplyingConfiguration(
        $.NSImageSymbolConfiguration.configurationWithPaletteColors($([black]))));

  const pad = 7, gap = 4, h = 18, t = label.size, b = bulb.size;
  const w = Math.ceil(pad + b.width + gap + t.width + pad);
  const rep = $.NSBitmapImageRep.alloc
    .initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
      null, w * 2, h * 2, 8, 4, true, false, 'NSCalibratedRGBColorSpace', 0, 0);
  rep.size = $.NSMakeSize(w, h);  // удвічі більше пікселів, ніж пунктів: чітко на Retina
  $.NSGraphicsContext.setCurrentContext($.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep));
  $.NSColor.colorWithSRGBRedGreenBlueAlpha(1, 0.8, 0, 1).setFill;
  $.NSBezierPath.bezierPathWithRoundedRectXRadiusYRadius($.NSMakeRect(0, 0, w, h), 5, 5).fill;
  bulb.drawInRect($.NSMakeRect(pad, (h - b.height) / 2, b.width, b.height));
  label.drawAtPoint($.NSMakePoint(pad + b.width + gap, (h - t.height) / 2));
  $.NSGraphicsContext.currentContext.flushGraphics;
  return rep.representationUsingTypeProperties(4, $()).base64EncodedStringWithOptions(0).js;
}
"""


def bar_line(title, light):
    """Перший рядок для SwiftBar. Без явного кольору macOS сама бере колір рядка меню."""
    if light is None:  # стан невідомий
        return title
    if not light:
        return f"{title} | sfimage=lightbulb.slash.fill"
    png = osa(BADGE, title, lang="JavaScript")
    return f"| image={png}" if png else f"{title} | sfimage=lightbulb.fill"


def clean(line):
    return " ".join(line.replace("|", "/").split())


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    if sys.argv[1:] == ["address"]:
        set_address()
        return
    if sys.argv[1:2] in (["on"], ["off"], ["schedule"]):
        set_manual(*sys.argv[1:3])
        return
    title, light, menu, buttons = "—", None, [], []
    try:
        conf = load_conf()
        if conf:
            address, group = conf
            menu = [f"Адреса: {address} · Група: {group}" if address
                    else f"Група: {group}"]
            title, light, line, planned, active, until = render(
                fetch(), datetime.now(KYIV), group, load_manual())
            if active:
                menu.insert(0, "Позначено вручну, за графіком "
                            + ("світло є" if planned else "світла нема"))
                buttons = [("Повернути за графіком", "schedule", 0)]
            elif planned:
                buttons = [("Світла вже нема", "off", until or 0)]
            else:
                buttons = [("Світло вже є", "on", until or 0)]
        else:
            line = "Вкажи адресу"
    except RuntimeError as e:
        line = str(e)
    except Exception as e:
        line = f"Незрозуміла відповідь Ясно: {type(e).__name__}: {e}"
    print(bar_line(title, light) + "\n---")
    for item in [line] + menu:
        print(clean(item))
    for name, state, until in buttons:
        print(f'{name} | bash="{SCRIPT}" param1={state} param2={until} terminal=false refresh=true')
    print(f'Вказати адресу або групу… | bash="{SCRIPT}" param1=address terminal=false refresh=true')


if __name__ == "__main__":
    main()
