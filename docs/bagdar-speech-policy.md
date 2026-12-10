# Speech policy

Date: 2026-12-07
Scope: everything Bagdar says apart from obstacle alerts. Obstacle alerts
and the six cues are in `bagdar-core-alert-policy.md`; this document uses
the same cues and the same words.

## Accuracy

- Bagdar never says the path is clear. The status says "No obstacles
  reported. Keep using your cane." An empty scene description says
  "Nothing recognized."
- No distance in metres from the single camera. The scene description and
  the object finder use distance only to sort objects or to decide that an
  object was found; they never say it. Object alerts, corridor hints,
  livestock announcements, the research status panel and the box overlay
  don't say or show it either. Only measured ranges may use the metre word
  (`approx_meters`): the smart-cane pod's range and GPS navigation
  distances. `test/no_camera_metres_test.dart` fails if any other file
  uses it.
- Objects are named by the alert rule: a name only after 3 frames at
  average confidence 0.6 or higher, otherwise "obstacle" ("something" when
  it is approaching). Alerts name only person, bicycle, motorcycle,
  vehicle and dog. The scene description, which the user asks for, also
  names other classes ("Bench ahead.") under the same confidence rule.
- The scene description never reports a traffic-light colour.
- Battery messages give the level, not an estimate of time left.
- Instructions name controls that exist on the screen. While the camera is
  blocked: "The screen has Retry camera permission and Camera system
  settings buttons", not gestures that are switched off.
- The on-screen status line uses string keys. It never shows an exception
  or a hard-coded Russian line.

## Order and length

- Action first, reason second: "Use your cane. Battery is low, so Bagdar
  checks the ground less often." "Wipe the lens. It looks smeared."
  "Slow down. You are running."
- No preamble before the answer ("Describing…" is gone).
- The privacy notice for voice commands is said the first time only. It is
  said again only if the microphone permission has to be asked for again.

The system status depends on the verbosity setting
(`InspectionSystemStatus.spokenTextFor`):

| Verbosity | What is said | Example (everything works) |
|---|---|---|
| Minimal | The observation, plus "Some services are limited." when they are | "No obstacles reported. Keep using your cane. Battery 64 percent." |
| Normal | The observation, the overall service state, only the services with a problem | "No obstacles reported. Keep using your cane. Services are running. Battery 64 percent." |
| Detailed | Everything: observation, clearance, movement, all eight services | 60–70 words, as before |

The scene description puts ground hazards first, then up to 2, 3 or 5
objects (minimal, normal, detailed), most urgent first. The same sentence
is said once.

## Words and numbers

- The scene description and the object finder reuse the alert templates
  (`object_side_*`, `object_approaching_*`, `generic_obstacle_*`), so
  "on the left" means the same thing everywhere. Left, ahead and right come
  from `boxSide` in `lib/utils/distance_utils.dart`, the rule the alerts
  use: a box that touches the middle third of the view is ahead.
- Numbers with a unit go through `lib/models/spoken_numbers.dart`:
  - Russian has three forms: 1 секунду, 2 секунды, 5 секунд; 1 процент, 2 процента, 5 процентов.
  - Kazakh keeps the noun singular: 5 секунд, 50 пайыз.
  - English: 1 second, 3 seconds.
- `sos_fall_countdown` and `vc_battery_status` are templates with a
  `{count}` slot.

## Priority

`TtsService` has three levels. The speaking code picks the level by what
the message is for, not by how important it sounds.

| Level | Used for |
|---|---|
| critical | STOP alerts; fall countdown and SOS (emergency, never interrupted by anything else) |
| warning | Hazard warnings; sensing that got worse (lens, visibility, tilt, shaking, running, battery low); system failures (start, camera, permission, app hidden) |
| info | Status, prompts, text read aloud, scene description, settings and QR confirmations, battery 50 %, object finder |

Rules:

- A STOP interrupts anything except emergency speech.
- A warning cuts off information that is playing. The information is
  dropped, not resumed: it may be out of date, and the user can ask again.
  The exception is a voice-command prompt ("Say a command"). It is short
  and the user is waiting to answer it, so the warning is said right after
  it. Cutting it off would end the voice session. A STOP still cuts it off.
- The 1 s pause between sentences applies only before information. A
  warning is said as soon as the voice is free.
- Queued information or warnings older than 5 s are dropped; queued
  critical speech older than 4 s is dropped.
- System failures are warnings, not critical. They never cut off a STOP.
  While the camera is down there are no obstacle alerts to protect anyway.
- "Found it" in the object finder is information.

Tests: `test/tts_speech_priority_test.dart`.

## Repetition

- Lens and visibility messages keep their per-type cooldown.
- Phone tilted: once per 20 s, only if the tilt lasts 3 s.
- Camera blocked or failed: every 15 s until fixed.
- While the camera image or relative depth is lost, the inspection says so every 15 s until it
  comes back (`observation_camera_unavailable`, `observation_camera_image_unavailable`,
  `observation_camera_dark`, `observation_depth_unavailable`). Live warnings need both, so
  without them the app cannot warn about anything. Other observation messages are said once.
  Tests: `test/observation_freshness_test.dart`.
- Object finder: "I don't see the keys" once when a seen object is lost,
  then "Still searching" every 20 s. "Lost" is never said about an object
  that was not seen.
- Fall countdown ticks replace each other in the queue.

## Cues with speech

Speech and cue say the same thing:

| Situation | Cue |
|---|---|
| Something failed: camera, OCR found no text, QR could not be applied, a setting is already at its limit | PROBLEM |
| Lens, visibility, phone tilt (through the camera-safety runtime) | PROBLEM; "Visibility restored" gets DONE |
| Something worked: QR found, QR applied, setting changed, tutorial step done | DONE |
| Fall detected, SOS sending, SOS sent, SMS app or dialer opened | SOS (not STOP: STOP means "obstacle, stop walking") |
| SOS not sent or not confirmed, including a follow-up SOS | PROBLEM |
| Fall countdown cancelled | DONE |
| Fall countdown at 5 seconds | SOS |
| Other fall countdown ticks and prompts | none (no DONE pulse on every tick) |
| Object finder beacon | TICK, faster when the object is in the middle |
| Riding an escalator | none |

Sounds outside the six cues, kept on purpose:

- Heartbeat: a soft click every 30 s, skipped within 10 s of a STOP. It
  tells a user with the screen off that Bagdar is still running. One timer
  serves every mode; pitch-black mode no longer adds a second one.
- Listening beep: the Android system beep just before the microphone
  opens (`OnboardingVoicePlugin.kt`). It tells the user when to speak.

Known leftovers, research builds only: the payment chime
(`payment_sms_service.dart`) and the escalating "phone abandoned"
vibration.

## Languages

- Spoken text uses `S.say(key)`. It follows the spoken language, which can
  differ from the screen language. Screen text uses `S.get(key)`.
- With no Kazakh voice, speech is Russian text read by the Russian voice
  (`setAlertLanguage(AppLanguage.ru)`); the screen stays Kazakh. Before
  this, the Russian voice read transliterated Kazakh. Any Kazakh text that
  still reaches that voice is transliterated.
- With no voice for the chosen language, speech falls back to English as
  before.
- `test/string_keys_coverage_test.dart` checks that every literal key in
  `lib/` exists in Russian, Kazakh and English. The only exception is
  `tts_fallback_ru`, which is always said in Russian.
- Not converted to `S.say` (research only): `voice_command_dispatcher.dart`,
  `object_memory_service.dart`, `payment_sms_service.dart`,
  `language_packs_screen.dart`.

## Screen readers

- The QR screens do not speak on opening when TalkBack is on; TalkBack
  reads the title and hint itself.
- The gesture tutorial skips its speech with TalkBack on (unchanged).

## Kazakh text for native review

All Kazakh below is new or changed and needs a native speaker.

| Key | Kazakh | English |
|---|---|---|
| `battery_low_depth_degraded` | Таяғыңызды қолданыңыз. Заряд төмен, сондықтан Bagdar жолды сирек тексереді. | Use your cane. Battery is low, so Bagdar checks the ground less often. |
| `battery_low_critical` | Таяғыңызды қолданыңыз. Заряд өте төмен, Bagdar ең үнемді режимде жұмыс істейді. | Use your cane. Battery critical, Bagdar is in its lowest power mode. |
| `battery_50_remaining` | Заряд 50 пайыз. | Battery 50 percent. |
| `battery_30_warning` | Заряд 30 пайыз. Телефонды жақын арада зарядтаңыз. | Battery 30 percent. Charge the phone soon. |
| `battery_15_critical` | Заряд 15 пайыз. Телефонды қазір зарядтаңыз. | Battery 15 percent. Charge the phone now. |
| `running_detected` | Баяулаңыз. Сіз жүгіріп жатырсыз. | Slow down. You are running. |
| `lifecycle_background` | Bagdar-ды экранға қайтарыңыз. Қосымша жиналып тұрғанда сканерлеу жұмыс істемейді. | Bring Bagdar back to the screen. Scanning stops while it is hidden. |
| `camera_partial_blocked` | Линзаны тексеріңіз. Камера ішінара жабық. | Check the lens. The camera is partly blocked. |
| `camera_smear` | Линзаны сүртіңіз. Ол ластанған. | Wipe the lens. It looks smeared. |
| `camera_droplet` | Линзаны сүртіңіз. Онда тамшы болуы мүмкін. | Wipe the lens. There may be a drop of water on it. |
| `observation_camera_dark` | Линзаны тексеріңіз. Камерадағы көрініс тым қараңғы. | Check the lens. The camera image is too dark. |
| `thermal_warm_move_to_shade` | Мүмкін болса, көлеңкеге өтіңіз. Телефон қызып кетті, сондықтан Bagdar сирек сканерлейді. | Move to shade if you can. The phone is warm, so Bagdar scans less often. |
| `phone_tilted_sideways` | Телефонды тіктеп ұстаңыз. Ол бүйірге еңкейген. | Hold the phone upright. It is tilted sideways. |
| `init_failed` | Тоқтаңыз. Bagdar іске қосылмады. Қосымшаны қайта іске қосыңыз. | Stop where you are. Bagdar failed to start. Restart the app. |
| `camera_init_failed_critical` | Қосымшаны қайта іске қосыңыз. Камера істемей тұр, Bagdar ештеңе көрмейді. | Restart the app. The camera failed and Bagdar cannot see. |
| `shake_warning` | Телефонды тұрақтырақ ұстаңыз. Камера қатты дірілдейді. | Hold the phone steadier. The camera is shaking. |
| `misalign_no_detections` | Телефонды тіктеп ұстаңыз. Ұзақ уақыт ештеңе танылмады. | Hold the phone upright. Nothing has been recognized for a while. |
| `spatial_analysis_limited` | Таяғыңызды қолданыңыз. Айналаны дұрыс бағалай алмаймын. | Use your cane. I can't reliably assess your surroundings. |
| `fall_detector_unavailable` | Құлау датчигі қолжетімсіз. Автоматты SOS өшірілді. | Fall detector unavailable. Automatic SOS disabled. |
| `camera_perm_recovery_tts` | Камераға рұқсат беріңіз. Онсыз Bagdar ештеңе көрмейді. Экранда «Камера рұқсатын қайта сұрау» және «Камераның жүйе баптаулары» батырмалары бар. | Allow camera access. Bagdar cannot see without it. The screen has Retry camera permission and Camera system settings buttons. |
| `sos_fall_countdown` | SOS {count}тан кейін. ("SOS 10 секундтан кейін.") | SOS in {count}. |
| `sos_fall_are_you_ok` | Жағдайыңыз жақсы ма? Болдырмау үшін «SOS-ты болдырмау» түймесін басып, растаңыз. | Are you OK? To cancel, press Cancel SOS and confirm. |
| `ocr_timeout` | Мәтін табылмады. Қайталап көріңіз. | No text found. Try again. |
| `vc_battery_status` | Заряд {count}. ("Заряд 64 пайыз.") | Battery {count}. |
| `test_alert_prefix` | Тест. | Test. |
| `status_initializing` | Іске қосылуда… | Starting… |
| `status_camera_starting` | Камера іске қосылуда… | Starting camera… |
| `status_start_failed` | Іске қосу сәтсіз. Қосымшаны қайта іске қосыңыз. | Start failed. Restart the app. |
| `status_camera_error` | Камера қатесі. | Camera error. |
| `language_name_ru` / `_kk` / `_en` | орыс тілі / қазақ тілі / ағылшын тілі | Russian / Kazakh / English |
| `inspection_short_notChecked` | Камера нәтижесі әлі жоқ. | No camera results yet. |
| `inspection_short_unavailable` | Камера нәтижесі қолжетімсіз. | Camera results are unavailable. |
| `inspection_short_stale` | Камера деректері ескірді. | Camera data is out of date. |
| `inspection_short_adjustPhone` | Телефонның қалпын түзетіңіз. | Adjust the phone position. |
| `inspection_short_noObstacleReported` | Кедергі байқалмады. Таяғыңызды қолдана беріңіз. | No obstacles reported. Keep using your cane. |
| `inspection_short_possibleObstacle` | Кадрда кедергі болуы мүмкін. Қашықтығы белгісіз. | Possible obstacle in view. Distance unknown. |
| `inspection_short_limited` | Кейбір қызметтер шектеулі жұмыс істейді. | Some services are limited. |
| `scene_hazard_*` | төмен баспалдақ, жоғары баспалдақ, шұңқыр, бордюр, төмен баспалдақ (low curb), төмен түсетін баспалдақтар, кеуде деңгейіндегі кедергі, шыны есік болуы мүмкін, тайғанақ жер болуы мүмкін, кедергі | step down, step up, pothole, curb, low curb, stairs down, obstacle at chest height, possible glass door, possibly slippery ground, obstacle |
| `scene_hazard_near_feet` | Аяғыңыздың жанында бір нәрсе бар. | Something near your feet. |
| `depth_unavailable_street` (2026-12-09: the last two sentences were missing in Kazakh) | Назар аударыңыз: еден деңгейіндегі кедергілерге қауіпсіздік өшірілген. Бордюр, баспалдақ және шұңқырды анықтау жұмыс істемейді. Таяғыңызды қолданыңыз. | Warning: floor-level obstacle safety is off on this device. Curb, stair and pothole detection are not active. Please use your cane |
| Voice privacy notice (`inspection_voice_commands.dart`) | Бір қысқа жауап. Тек Android құрылғысында тану. Жазбалар мен мәтін сақталмайды. | One short answer. Android on-device recognition only. Audio and transcripts are not saved. |

Existing Kazakh lines that also look doubtful:

- `waypoint_near` "Сіз жақынсыз" is followed by the place name, so it
  reads "You are near X" in English word order. Kazakh would put the place
  first, with a dative ending.
- `vc_battery_status` and the battery lines use "Заряд"; "Батарея заряды"
  may be more natural.
- `hazard_low_curb` ("Алда төмен баспалдақ.") and `hazard_step_down`
  ("Төмен баспалдақ") use the same words, so a low curb and a step down
  sound the same in Kazakh. The scene description copies this.
- "Bagdar-ды": check the suffix on the Latin name.
