"""
Мост от лаунчера к camoucore (официальному генератору личностей Camoufox).

Запускается портативным Python из runtime\\python (install-runtime.cmd):

    python camoucore_bridge.py <команда>   < запрос.json   > ответ.json

Команды:
    geo        {"ip": "1.2.3.4"} -> страна, пояс, координаты, язык по базе GeoIP
    lookup     {"ip": "1.2.3.4", "asnDb": путь | null} -> страна, пояс, координаты
               (GeoIP) и ASN с организацией (DB-IP ASN Lite, runtime\\data\\asn);
               ошибки баз — в geoError / asnError, а не кодом 1
    generate   {"exe": путь к camoufox.exe, "os": "windows", "ip": "1.2.3.4" | null,
                "country": "ID" | null, "locale": "en-US,en" | null,
                "preset": true | {...} | null,
                "screen": {"width": 1920, "height": 1080} | null}   экран монитора, CSS px
               -> {"config": {...}, "prefs": {...}, "warnings": [...], "info": {...}}
    geoip-update {} -> заново скачать базу GeoIP (сам camoucore больше не загружает её
               посреди проверки прокси, см. _redirect_geoip)

Ответ — JSON в stdout (UTF-8). Ошибка — текст в stderr и код 1.

generate — гибрид: fpgen генерирует отпечаток «типичного пользователя» страны
выхода прокси (условие location.country) вместе с его языками, остальное
(согласованность, WebGL, шрифты, голоса, mediaDevices, seed'ы canvas/audio/
шрифтов) дополняет launch_options() camoucore, как при собственном запуске.
Пояс, координаты и WebRTC-IP — из GeoIP по IP выхода. Браузер при этом не
запускается для личности; camoucore лишь один раз открывает движок без
подмены, чтобы узнать, на какой видеокарте выполняется отрисовка (как и сам camoucore).
"""

import json
import os
import sys
import warnings
from pathlib import Path

RUNTIME = Path(__file__).resolve().parent.parent / 'runtime'
GEOIP_DIR = RUNTIME / 'data' / 'geoip'


def _redirect_geoip() -> None:
    """База GeoIP — в runtime\\data\\geoip (одна на VM и хост), а не в профиль пользователя.

    camoucore сам перекачивает базу (~120 МБ), если она собрана больше 8 дней
    назад и не проверялась сутки, — прямо внутри get_geolocation(). На медленной
    сети это минуты ожидания раз в сутки посреди «Проверить прокси» или
    генерации. Поэтому есть база — берём её как есть; обновление — отдельной
    командой geoip-update. Нет базы — camoucore загружает её сам.
    """
    import camoucore.geolocation as geo

    geo.GEOIP_DIR = GEOIP_DIR
    geo.MMDB_DIR = GEOIP_DIR / 'mmdb'
    geo.GEOIP_CONFIG = GEOIP_DIR / 'config.yml'
    geo.needs_update = lambda config=None: False


def _geoip_age_days():
    """Возраст данных базы GeoIP в днях (по её метаданным) или None."""
    import camoucore.geolocation as geo

    try:
        return geo._build_age_days(geo.get_mmdb_path('ipv4', geo.load_geoip_config()))
    except Exception:
        return None


def cmd_geoip_update(req: dict) -> dict:
    """Заново скачать базу GeoIP (то, что camoucore делал сам раз в неделю)."""
    import camoucore.geolocation as geo

    _redirect_geoip()
    before = _geoip_age_days()
    geo.download_mmdb()
    after = _geoip_age_days()
    return {'before_days': before, 'after_days': after}


# Предупреждения camoucore, которые для лаунчера значат другое или ничего.
_WARNING_TEXTS = (
    # Отпечаток генерирует тот же fpgen, только с условием страны.
    ('Passing your own fingerprint', None),
    # Без прокси (только страна) пояс задаёт лаунчер — от типичного пользователя страны.
    ('Please use the `geoip` parameter',
     'без прокси пояс взят у типичного пользователя страны, координат нет: '
     'когда появится прокси, «Проверить прокси» → «Применить к личности» задаст пояс и координаты по его адресу'),
    ('Canvas and WebGL readback return random data',
     'личность заявляет другую видеокарту, чем та, на которой выполняет отрисовку эта машина (VM, '
     'программная отрисовка или другая ОС): пиксели canvas и WebGL сформирует эта машина. '
     'Шум canvas camoucore (случайные пиксели, как в LibreWolf) лаунчер при запуске '
     'отключает — его обнаруживают сервисы проверки; вернуть — переключатель «Шум canvas». На хосте с '
     'настоящей видеокартой и той же ОС личность заявит её же.'),
)


def _warning_texts(records) -> list:
    seen, out = set(), []
    for r in records:
        text = f'{r.category.__name__}: {r.message}'
        for needle, replacement in _WARNING_TEXTS:
            if needle in str(r.message):
                text = replacement
                break
        if text and text not in seen:
            seen.add(text)
            out.append(text)
    return out


def cmd_geo(req: dict) -> dict:
    _redirect_geoip()
    from camoucore.geolocation import get_geolocation

    ip = str(req['ip']).strip()
    g = get_geolocation(ip)
    loc = g.locale
    return {
        'ip': ip,
        'country': loc.region,
        'timezone': g.timezone,
        'latitude': g.latitude,
        'longitude': g.longitude,
        'accuracy': g.accuracy,
        'locale': loc.as_string,
        'config': g.as_config(),
        'dbAgeDays': _geoip_age_days(),
    }


ASN_DB = RUNTIME / 'data' / 'asn' / 'dbip-asn-lite.mmdb'


def cmd_lookup(req: dict) -> dict:
    """Всё об адресе выхода, что знают локальные базы: GeoIP camoucore (страна,
    пояс, координаты) и DB-IP ASN Lite (провайдер). Ошибка одной базы не мешает
    другой: она записывается в geoError / asnError."""
    ip = str(req['ip']).strip()
    out = {'ip': ip}
    try:
        _redirect_geoip()
        from camoucore.geolocation import get_geolocation

        g = get_geolocation(ip)
        out.update({'country': g.locale.region, 'timezone': g.timezone,
                    'latitude': g.latitude, 'longitude': g.longitude, 'dbAgeDays': _geoip_age_days()})
    except Exception as exc:
        out['geoError'] = f'{type(exc).__name__}: {exc}'
    db = Path(req.get('asnDb') or ASN_DB)
    if not db.exists():
        out['asnError'] = 'нет базы ASN (провайдер по IP): install-runtime.cmd -UpdateAsn или «Обновить базу ASN» в разделе «Движок»'
        return out
    try:
        import time
        import maxminddb

        with maxminddb.open_database(str(db)) as reader:
            rec = reader.get(ip) or {}
            out['asnDbAgeDays'] = round((time.time() - reader.metadata().build_epoch) / 86400, 1)
        if rec.get('autonomous_system_number') is not None:
            out['asn'] = int(rec['autonomous_system_number'])
            out['asnOrg'] = rec.get('autonomous_system_organization')
        else:
            out['asnError'] = f'адреса {ip} нет в базе ASN'
    except Exception as exc:
        out['asnError'] = f'база ASN: {type(exc).__name__}: {exc}'
    return out


def _decode_config(env: dict) -> dict:
    parts = []
    i = 1
    while f'CAMOU_CONFIG_{i}' in env:
        parts.append(env[f'CAMOU_CONFIG_{i}'])
        i += 1
    return json.loads(''.join(parts)) if parts else {}


def cmd_generate(req: dict) -> dict:
    _redirect_geoip()
    from camoucore.camoufox.fingerprints import Screen, generate_fingerprint
    from camoucore.camoufox.utils import launch_options

    exe = req['exe']
    os_name = req.get('os') or 'windows'
    ip = req.get('ip') or None
    country = (req.get('country') or '').upper() or None
    locale = req.get('locale') or None
    preset = req.get('preset')
    info = {'os': os_name, 'country': None, 'source': None, 'locale': None}
    # Экран монитора (CSS px): fpgen подбирает оборудование под него. Условие мягкое —
    # если под такой экран в данных ничего нет, camoucore генерирует без него;
    # точный экран лаунчер всё равно задаёт сам после генерации.
    scr = req.get('screen') or {}
    bound = None
    if scr.get('width') and scr.get('height'):
        w, h = int(scr['width']), int(scr['height'])
        bound = Screen(min_width=w, max_width=w, min_height=h, max_height=h)

    with warnings.catch_warnings(record=True) as caught:
        warnings.simplefilter('always')
        kwargs = dict(
            executable_path=exe,
            os=os_name,
            headless=False,
            # Предупреждения camoucore (LeakWarning) не глушим: они идут в отчёт.
            i_know_what_im_doing=False,
            # Расширения (uBlock Origin) устанавливает лаунчер сам, через профиль.
            exclude_addons=_all_default_addons(),
        )
        if ip:
            kwargs['geoip'] = ip
        if preset:
            kwargs['fingerprint_preset'] = preset
            info['source'] = 'preset'
        else:
            fp = None
            region = None
            if country:
                try:
                    fp = generate_fingerprint(os=os_name, screen=bound, location={'country': country})
                    info['country'] = country
                    region = {'languages': fp.get('languages'), 'timeZone': (fp.get('intl') or {}).get('timeZone')}
                except Exception as exc:  # мало данных по стране для Firefox на этой ОС
                    region = _region_hint(country)
                    note = 'языки и пояс — по всем браузерам страны' if region else 'регион не учтён'
                    warnings.warn(f'fpgen: Firefox на {os_name} в {country} не встречается в данных ({type(exc).__name__}); оборудование — без учёта страны, {note}')
            if fp is None:
                fp = generate_fingerprint(os=os_name, screen=bound)
            kwargs['fingerprint'] = fp
            info['source'] = 'fpgen'
            # Языки типичного пользователя страны: fpgen генерирует их вместе с остальным.
            if not locale and region and region.get('languages'):
                locale = [str(x) for x in region['languages'] if x]
            # Без IP выхода пояс берётся у того же пользователя страны.
            if not ip and region and region.get('timeZone'):
                kwargs['config'] = {'timezone': str(region['timeZone'])}
                info['timezone'] = str(region['timeZone'])
        if locale:
            kwargs['locale'] = locale
            info['locale'] = locale if isinstance(locale, str) else ', '.join(locale)
        opts = launch_options(**kwargs)

    config = _decode_config(opts['env'])
    config.pop('addons', None)
    prefs = dict(opts.get('firefox_user_prefs') or {})
    notes = _warning_texts(caught)
    age = _geoip_age_days() if ip else None
    if age is not None and age > 60:
        notes.append(f'база GeoIP собрана {int(age)} дн. назад: страна и пояс по IP могут быть устаревшими '
                     '(обновить: install-runtime.cmd -UpdateGeoip)')

    # Ключи, которых нет в схеме этого движка (properties.json рядом с exe),
    # браузер всё равно не прочтёт: убираем и говорим об этом.
    schema = Path(exe).parent / 'properties.json'
    if schema.exists():
        known = {e.get('property') for e in json.loads(schema.read_text(encoding='utf-8')) if isinstance(e, dict)}
        unknown = sorted(k for k in config if k not in known)
        for k in unknown:
            config.pop(k)
        if unknown:
            notes.append(f'нет в схеме движка, убраны: {", ".join(unknown)}')
    return {'config': config, 'prefs': prefs, 'warnings': notes, 'info': info}


def _region_hint(country: str):
    """Языки и пояс случайного пользователя страны по всем браузерам fpgen."""
    from camoucore.fpgen_model import load_fpgen

    try:
        out = load_fpgen().Generator().generate(location={'country': country}, target=('languages', 'intl.timeZone'))
    except Exception:
        return None
    tz = out.get('intl.timeZone') if 'intl.timeZone' in out else (out.get('intl') or {}).get('timeZone')
    return {'languages': out.get('languages'), 'timeZone': tz}


def _all_default_addons():
    from camoucore.camoufox.addons import DefaultAddons

    return list(DefaultAddons)


COMMANDS = {'geo': cmd_geo, 'lookup': cmd_lookup, 'generate': cmd_generate, 'geoip-update': cmd_geoip_update}


def main() -> int:
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stderr.reconfigure(encoding='utf-8')
    if len(sys.argv) != 2 or sys.argv[1] not in COMMANDS:
        print(f'команды: {", ".join(COMMANDS)}', file=sys.stderr)
        return 2
    # Телеметрию camoucore (счётчики антиботов) не отправляем.
    os.environ['CAMOUFOX_TELEMETRY'] = '0'
    os.environ['DO_NOT_TRACK'] = '1'
    # camoucore печатает сообщения и в stdout; ответ — только наш JSON.
    real_stdout = sys.stdout
    sys.stdout = sys.stderr
    try:
        req = json.loads(sys.stdin.buffer.read().decode('utf-8-sig') or '{}')
        result = COMMANDS[sys.argv[1]](req)
    except Exception as exc:
        print(f'{type(exc).__name__}: {exc}', file=sys.stderr)
        return 1
    finally:
        sys.stdout = real_stdout
    real_stdout.write(json.dumps(result, ensure_ascii=False))
    real_stdout.flush()
    return 0


if __name__ == '__main__':
    sys.exit(main())
