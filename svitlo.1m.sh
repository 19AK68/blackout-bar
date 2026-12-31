#!/usr/bin/python3
"""SwiftBar: таймер світла за групою в Києві та Київській області (дані outage-data-ua)."""
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

URL = "https://raw.githubusercontent.com/uapowerguardkit/outage-data-ua/main/data/{}.json"
REGIONS = {"kyiv": "Київ", "kyiv-region": "Київська область"}  # назва файлу в джерелі: назва в меню
SCRIPT = os.path.abspath(__file__)
CONF = os.path.join(os.path.dirname(SCRIPT), "svitlo.conf")
KYIV = ZoneInfo("Europe/Kyiv")
# Чи є світло в першій і другій половині години. Можливі відключення рахуємо як «світло є».
HOURS = {
    "yes": (True, True), "no": (False, False),
    "first": (False, True), "second": (True, False),
    "maybe": (True, True), "mfirst": (True, True), "msecond": (True, True),
}
EMERGENCY_PAUSE = 30 * 60  # під час екстрених перевіряємо дані двічі на годину


class Emergency(Exception):
    """Екстрені відключення: графіки не діють."""


def fetch(region):
    r = subprocess.run(["/usr/bin/curl", "-fsS", "-m", "15", URL.format(region)],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        err = r.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError("Джерело графіка не відповідає: " + (err or f"curl {r.returncode}"))
    try:
        return json.loads(r.stdout)
    except ValueError:
        raise RuntimeError("Джерело графіка не відповідає: замість JSON прийшло щось інше")


def is_emergency(data):
    """Окремої ознаки екстрених відключень у джерелі нема, лише текст оголошення."""
    text = ((data.get("attention") or {}).get("text") or "").casefold()
    return "екстрен" in text and not re.search("скасован|завершен|припинен", text)


def day_slots(data, group, day):
    """Півгодинні слоти (початок, кінець, чи є світло) у хвилинах від півночі.
    Порожній список, якщо цієї доби в графіку ще нема."""
    for key, groups in data["fact"]["data"].items():
        if datetime.fromtimestamp(int(key), KYIV).date() != day:
            continue
        if "GPV" + group not in groups:
            raise RuntimeError(f"У графіку нема групи {group}")
        slots = []
        for hour, value in sorted(groups["GPV" + group].items(), key=lambda h: int(h[0])):
            start = (int(hour) - 1) * 60
            first, second = HOURS.get(value, (None, None))
            slots += [(start, start + 30, first), (start + 30, start + 60, second)]
        return slots
    return []


def manual_active(manual, slots, now, midnight):
    """Чи діє ще ручна позначка (стан, коли поставлено, коли графік мав її наздогнати).
    Вона гасне назавжди, щойно графік після неї хоч раз дійшов до того самого стану."""
    state, at, until, _ = manual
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
    стан за графіком, чи діє ручна позначка, коли графік сам змінить стан,
    відколи за графіком триває теперішній стан)."""
    now = now.replace(second=0, microsecond=0)
    midnight = now.replace(hour=0, minute=0)
    if is_emergency(data):
        raise Emergency
    today = day_slots(data, group, now.date())
    tomorrow = day_slots(data, group, now.date() + timedelta(days=1))
    if not today:
        raise RuntimeError("Графіка на сьогодні нема")

    # Дві доби поспіль на одній шкалі хвилин від сьогоднішньої півночі.
    slots = today + [(a + 1440, b + 1440, l) for a, b, l in tomorrow]
    minute = now.hour * 60 + now.minute
    light = next((l for a, b, l in slots if a <= minute < b), None)
    if light is None:
        raise RuntimeError("У графіку нема даних на цей час")

    planned = light
    active = bool(manual) and manual_active(manual, slots, now, midnight)
    # Коли за графіком настане протилежний стан: доти й діє ручна позначка.
    catch_up = next((a for a, b, l in slots if a > minute and l == (not planned)), None)
    until = catch_up and int((midnight + timedelta(minutes=catch_up)).timestamp())
    # Відколи триває теперішній стан за графіком (раніше півночі даних нема).
    begin = minute
    for a, b, l in reversed(slots):
        if a <= begin <= b and l == planned:
            begin = a
    since = int((midnight + timedelta(minutes=begin)).timestamp())
    info = (planned, active, until, since)
    if active:
        light = not planned
        if light:  # світло поза графіком: рахуємо, скільки його вже не мало б бути
            over = int(now.timestamp() - (manual[3] or since)) // 60
            over = f"{over // 60}:{over % 60:02d}"
            back = f", за графіком увімкнуть о {midnight + timedelta(minutes=catch_up):%H:%M}" \
                if catch_up else ""
            return (f"+{over}", light,
                    f"Світло є поза графіком {over}, можуть вимкнути будь-коли{back}", *info)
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
        if end == 1440 and not tomorrow:
            # Що після півночі, ще невідомо, тож рахуємо час до 24:00.
            left = 1440 - minute
            return (f"{left // 60}:{left % 60:02d}", light,
                    f"{state} щонайменше до 24:00, графіка на завтра ще нема", *info)
        if end == 2880:
            return "—", light, f"{state} до кінця завтрашньої доби, далі графіка ще нема", *info
        return "—", light, f"{state}, коли перемкнуть, з графіка не видно", *info

    at = midnight + timedelta(minutes=switch)
    left = round((at.timestamp() - now.timestamp()) / 60)
    left = f"{left // 60}:{left % 60:02d}"
    verb = "вимкнуть" if light else "увімкнуть"
    return left, light, f"{state} ще {left}, {verb} о {at:%H:%M}", *info


# --- Налаштування ---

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
    """Повертає (регіон, адреса, група) або None, якщо групи ще нема. Адреса може бути порожня.
    У старих налаштуваннях регіону нема: тоді був лише Київ."""
    conf = read_conf()
    if not conf.get("group"):
        return None
    region = conf.get("region", "kyiv")
    if region not in REGIONS:
        raise RuntimeError("Невідомий регіон, вибери групу ще раз")
    return region, conf.get("address", ""), conf["group"]


def save_conf(region, group):
    """Нова група скидає ручну позначку й екстрені відключення: вони стосувалися старої."""
    write_conf({"region": region, "group": group})


def load_manual():
    m = re.match(r"(on|off) (\d+) (\d+)(?: (\d+))?$", read_conf().get("manual", ""))
    return (m.group(1) == "on", *(int(x or 0) for x in m.groups()[1:])) if m else None


def set_manual(state, until="0", since="0"):
    """state: on / off, або schedule, щоб повернутися до графіка."""
    conf = read_conf()
    conf.pop("manual", None)
    if state != "schedule":
        conf["manual"] = f"{state} {int(datetime.now().timestamp())} {int(until)} {int(since)}"
    write_conf(conf)


def load_emergency():
    """Коли джерело востаннє повідомило про екстрені відключення, або 0."""
    value = read_conf().get("emergency", "")
    return int(value) if value.isdigit() else 0


def save_emergency(at):
    conf = read_conf()
    conf.pop("emergency", None)
    if at:
        conf["emergency"] = str(at)
    write_conf(conf)


def osa(script, *args, lang="AppleScript"):
    """Запускає osascript; None, якщо натиснули «Скасувати»."""
    r = subprocess.run(["/usr/bin/osascript", "-l", lang, "-e", script, *args],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode:
        return None
    return r.stdout.decode("utf-8", "replace").rstrip("\n")


# Вікно на AppKit. argv: заголовок, пояснення, кнопка[, регіони в JSON, регіон, група].
# З регіонами [[код, назва, [групи]], …] показує два списки й повертає «код група»,
# без них це лише повідомлення.
WINDOW = """
ObjC.import('AppKit');
function run(argv) {
  const [title, info, button, json, region, group] = argv;
  const regions = json && JSON.parse(json);
  const yellow = $.NSColor.colorWithSRGBRedGreenBlueAlpha(0.902, 0.722, 0, 1);
  const app = $.NSApplication.sharedApplication;
  app.setActivationPolicy(1);

  const alert = $.NSAlert.alloc.init;
  alert.messageText = title;
  alert.informativeText = info;
  alert.icon = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription('lightbulb.fill', $())
    .imageWithSymbolConfiguration($.NSImageSymbolConfiguration.configurationWithPointSizeWeight(48, 0)
      .configurationByApplyingConfiguration(
        $.NSImageSymbolConfiguration.configurationWithPaletteColors($([yellow]))));
  alert.addButtonWithTitle(button);

  let regionList, groupList;
  if (regions) {
    alert.addButtonWithTitle('Скасувати').keyEquivalent = '\\u001b';
    const view = $.NSView.alloc.initWithFrame($.NSMakeRect(0, 0, 300, 68));
    const row = (name, y) => {
      const label = $.NSTextField.labelWithString(name);
      label.frame = $.NSMakeRect(0, y + 4, 70, 18);
      const list = $.NSPopUpButton.alloc.initWithFramePullsDown($.NSMakeRect(74, y, 226, 26), false);
      list.setAccessibilityLabel(name);
      view.addSubview(label);
      view.addSubview(list);
      return list;
    };
    regionList = row('Регіон', 38);
    groupList = row('Група', 4);
    regions.forEach(([, name]) => regionList.addItemWithTitle(name));
    regionList.selectItemAtIndex(Math.max(0, regions.findIndex(([code]) => code === region)));

    // Номери груп у регіонах різні, тож після зміни регіону групу треба вибрати знову.
    const save = alert.buttons.objectAtIndex(0);
    const check = () => { save.enabled = Number(groupList.indexOfSelectedItem) > 0; };
    const fill = chosen => {
      groupList.removeAllItems;
      groupList.addItemWithTitle('Вибери групу');
      const groups = regions[Number(regionList.indexOfSelectedItem)][2];
      groups.forEach(g => groupList.addItemWithTitle(g));
      groupList.selectItemAtIndex(groups.indexOf(chosen) + 1);
      check();
    };
    ObjC.registerSubclass({name: 'SvitloPicker', methods: {
      'regionChanged:': {types: ['void', ['id']], implementation: () => fill()},
      'groupChanged:': {types: ['void', ['id']], implementation: check},
    }});
    const picker = $.SvitloPicker.alloc.init;
    regionList.target = groupList.target = picker;
    regionList.action = 'regionChanged:';
    groupList.action = 'groupChanged:';
    fill(group);
    alert.accessoryView = view;
    alert.window.initialFirstResponder = regionList;
  }
  alert.layout;
  alert.window.level = 3;
  app.activateIgnoringOtherApps(true);
  const answer = alert.runModal;
  if (Number(answer) !== 1000) throw new Error('cancelled');
  return regions ? regions[Number(regionList.indexOfSelectedItem)][0] + ' '
    + groupList.titleOfSelectedItem.js : '';
}
"""


def group_names(data):
    """Групи, для яких у джерелі є графік, за порядком номерів."""
    names = {name[3:] for groups in data["fact"]["data"].values() for name in groups
             if re.match(r"GPV\d+\.\d+$", name)}
    if not names:
        raise RuntimeError("Джерело графіка не дало жодної групи")
    return sorted(names, key=lambda n: [int(x) for x in n.split(".")])


def set_group():
    """Дає вибрати регіон і групу зі списків."""
    try:
        regions = [[code, name, group_names(fetch(code))] for code, name in REGIONS.items()]
    except Exception as e:
        reason = str(e) if isinstance(e, RuntimeError) \
            else f"Незрозумілі дані графіка: {type(e).__name__}: {e}"
        osa(WINDOW, "Не вдалося отримати список груп", reason, "Закрити", lang="JavaScript")
        return
    conf = read_conf()
    answer = osa(WINDOW, "Вибери регіон і групу", "Група відключень для твоєї адреси.", "Зберегти",
                 json.dumps(regions), conf.get("region", "kyiv"), conf.get("group", ""),
                 lang="JavaScript")
    if answer is None:
        return
    region, group = answer.split(" ")
    save_conf(region, group)


# Малює лампочку і час чорним на жовтій чи оранжевій підкладці або білим на червоній, повертає PNG у base64.
BADGE = """
ObjC.import('AppKit');
function run([text, kind]) {
  const ink = kind === 'emergency' ? $.NSColor.whiteColor : $.NSColor.blackColor;
  const label = $.NSMutableAttributedString.alloc.init;
  label.mutableString.setString(text);
  const all = $.NSMakeRange(0, label.length);
  label.addAttributeValueRange('NSColor', ink, all);
  label.addAttributeValueRange('NSFont', $.NSFont.monospacedDigitSystemFontOfSizeWeight(13, 0.23), all);
  const bulb = $.NSImage.imageWithSystemSymbolNameAccessibilityDescription('lightbulb.fill', $())
    .imageWithSymbolConfiguration($.NSImageSymbolConfiguration.configurationWithPointSizeWeight(12, 0)
      .configurationByApplyingConfiguration(
        $.NSImageSymbolConfiguration.configurationWithPaletteColors($([ink]))));

  const pad = 4, gap = 3, h = 18, t = label.size, b = bulb.size;
  const w = Math.ceil(pad + b.width + gap + t.width + pad);
  const rep = $.NSBitmapImageRep.alloc
    .initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
      null, w * 2, h * 2, 8, 4, true, false, 'NSCalibratedRGBColorSpace', 0, 0);
  rep.size = $.NSMakeSize(w, h);  // удвічі більше пікселів, ніж пунктів: чітко на Retina
  $.NSGraphicsContext.setCurrentContext($.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep));
  $.NSColor.colorWithSRGBRedGreenBlueAlpha(
    ...({over: [1, 0.55, 0.1], emergency: [0.85, 0.1, 0.1]}[kind] || [1, 0.8, 0]), 1).setFill;
  $.NSBezierPath.bezierPathWithRoundedRectXRadiusYRadius($.NSMakeRect(0, 0, w, h), 5, 5).fill;
  bulb.drawInRect($.NSMakeRect(pad, (h - b.height) / 2, b.width, b.height));
  label.drawAtPoint($.NSMakePoint(pad + b.width + gap, (h - t.height) / 2));
  $.NSGraphicsContext.currentContext.flushGraphics;
  return rep.representationUsingTypeProperties(4, $()).base64EncodedStringWithOptions(0).js;
}
"""


def bar_line(title, light, kind=""):
    """Перший рядок для SwiftBar. Без явного кольору macOS сама бере колір рядка меню."""
    if kind == "emergency":
        png = osa(BADGE, title, kind, lang="JavaScript")
        return f"| image={png}" if png else f"{title} | sfimage=lightbulb.fill"
    if light is None:  # стан невідомий
        return title
    if not light:
        return f"{title} | sfimage=lightbulb.slash.fill"
    png = osa(BADGE, title, kind, lang="JavaScript")
    return f"| image={png}" if png else f"{title} | sfimage=lightbulb.fill"


def clean(line):
    return " ".join(line.replace("|", "/").split())


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    if sys.argv[1:] == ["group"]:
        set_group()
        return
    if sys.argv[1:2] in (["on"], ["off"], ["schedule"]):
        set_manual(*sys.argv[1:4])
        return
    title, light, kind, menu, notes, buttons = "—", None, "", [], [], []
    try:
        conf = load_conf()
        if conf:
            region, address, group = conf
            menu = [f"{address or REGIONS[region]} · Група: {group}"]
            seen = load_emergency()
            if 0 <= time.time() - seen < EMERGENCY_PAUSE - 30:
                raise Emergency
            data, now = fetch(region), datetime.now(KYIV)
            notes = [f"Графік оновлено: {data['fact'].get('update') or 'час невідомий'}"]
            title, light, line, planned, active, until, since = render(
                data, now, group, load_manual())
            if not day_slots(data, group, now.date() + timedelta(days=1)):
                notes.insert(0, "Графіка на завтра ще нема")
            if seen:
                save_emergency(0)
            kind = "over" if active and light else ""
            if active:
                menu.insert(0, "Позначено вручну, за графіком "
                            + ("світло є" if planned else "світла нема"))
                buttons = [("Повернути за графіком", "schedule", 0, 0)]
            elif planned:
                buttons = [("Світла вже нема", "off", until or 0, since)]
            else:
                buttons = [("Світло вже є", "on", until or 0, since)]
        else:
            line = "Вибери регіон і групу"
    except Emergency:
        at = load_emergency()
        if not 0 <= time.time() - at < EMERGENCY_PAUSE - 30:
            at = int(time.time())
            save_emergency(at)
        title, kind = "!", "emergency"
        line = "Екстрені відключення, графіки не діють"
        at = datetime.fromtimestamp(at, KYIV)
        menu.append(f"Перевірено о {at:%H:%M}, наступна перевірка о "
                    f"{at + timedelta(seconds=EMERGENCY_PAUSE):%H:%M}")
    except RuntimeError as e:
        line = str(e)
    except Exception as e:
        line = f"Незрозумілі дані графіка: {type(e).__name__}: {e}"
    print(bar_line(title, light, kind) + "\n---")
    for item in [line] + menu + notes:
        print(clean(item))
    for name, state, until, since in buttons:
        print(f'{name} | bash="{SCRIPT}" param1={state} param2={until} param3={since} terminal=false refresh=true')
    print(f'Регіон і група… | bash="{SCRIPT}" param1=group terminal=false refresh=true')


if __name__ == "__main__":
    main()
