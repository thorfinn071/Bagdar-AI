# Kazakh review form: alert and status lines, 2026-12-09

Bagdar says these lines while a blind or low-vision person is using it. The Kazakh lines below
are not in the native-review table of `docs/bagdar-speech-policy.md` (that table has its own 41
lines, also to review). They were taken from `lib/models/strings.dart` on 2026-12-09.

**Для проверяющего (по-русски).** Прочитайте казахскую строку вслух. Если она звучит естественно и
значит то же, что русская, поставьте «да». Если нет, напишите, как сказали бы вы. Важно: короткие
команды должны начинаться с действия («Тоқтаңыз.»), не обещать, что путь свободен, и не называть
расстояние в метрах. `{what}` заменяется словом из раздела `alert_what_*` («адам», «ит»…).

**For the reviewer (English).** Read each Kazakh line aloud. Mark "yes" if it sounds natural and
means the same as the Russian; otherwise write how you would say it. Short commands should start
with the action, never say the path is clear, and never give a distance in metres.

Questions to answer as well, from the speech policy:

- `hazard_low_curb` and `hazard_step_down` use the same words, so a low curb and a step down sound
  the same. What would tell them apart?
- "Заряд" or "Батарея заряды" for battery lines?
- Is "Bagdar-ды" the right suffix on the Latin name?
- `waypoint_near` puts the place after "Сіз жақынсыз". How should it read?

## Warnings while walking

| Key | Kazakh | Russian | English | OK? | Better wording |
| --- | --- | --- | --- | --- | --- |
| `object_approaching` | Нысан жақындап келеді | Объект приближается | Object approaching |  |  |
| `hazard_dead_zone` | Аяқ маңында қауіп | Опасность у ног | Hazard near your feet |  |  |
| `hazard_step_up` | Жоғары баспалдақ | Ступенька вверх | Step up |  |  |
| `hazard_pothole` | Шұңқыр | Яма | Pothole |  |  |
| `hazard_curb` | Бордюр | Бордюр | Curb |  |  |
| `hazard_stairs_down` | Төмен баспалдақ. Тоқтаңыз. | Лестница вниз. Остановитесь. | Stairs down. Stop. |  |  |
| `hazard_overhead` | Кеуде деңгейінде кедергі бар. Тоқтаңыз. | Препятствие на уровне груди. Остановитесь. | Obstacle at chest height. Stop. |  |  |
| `hazard_low_obstacle` | Алда аласа кедергі. Тоқтаңыз. | Низкое препятствие впереди. Остановитесь. | Low obstacle ahead. Stop. |  |  |
| `hazard_unknown` | Кедергі | Препятствие | Obstacle |  |  |
| `hazard_glass_door` | Алда шыны есік болуы мүмкін. Сақ болыңыз. | Возможно стеклянная дверь впереди. Будьте осторожны. | Possible glass door ahead. Be careful. |  |  |
| `hazard_slippery` | Абайлаңыз, тайғанақ болуы мүмкін. | Осторожно, возможно скользко. | Careful, might be slippery. |  |  |
| `hazard_warning` | Мүмкін кедергі — | Возможное препятствие — | Possible obstacle — |  |  |
| `generic_obstacle_ahead` | Алда кедергі бар. | Препятствие впереди. | Obstacle ahead. |  |  |
| `generic_obstacle_stop` | Тоқтаңыз. Алда кедергі бар. | Стоп. Препятствие впереди. | Stop. Obstacle ahead. |  |  |
| `generic_obstacle_stop_left` | Тоқтаңыз. Сол жақта кедергі бар. | Стоп. Препятствие слева. | Stop. Obstacle on the left. |  |  |
| `generic_obstacle_stop_right` | Тоқтаңыз. Оң жақта кедергі бар. | Стоп. Препятствие справа. | Stop. Obstacle on the right. |  |  |
| `generic_obstacle_stop_unplaced` | Тоқтаңыз. Жақын жерде кедергі бар. | Стоп. Препятствие рядом. | Stop. Obstacle nearby. |  |  |
| `generic_obstacle_left` | Сол жақта кедергі бар. | Слева препятствие. | Obstacle on the left. |  |  |
| `generic_obstacle_right` | Оң жақта кедергі бар. | Справа препятствие. | Obstacle on the right. |  |  |
| `generic_obstacle_overhead` | Тоқтаңыз. Бас деңгейінде кедергі. | Стоп. Препятствие на уровне головы. | Stop. Obstacle at head height. |  |  |
| `object_stop_left` | Тоқтаңыз. Сол жақта {what}. | Стоп. {what} слева. | Stop. {what} on the left. |  |  |
| `object_stop_right` | Тоқтаңыз. Оң жақта {what}. | Стоп. {what} справа. | Stop. {what} on the right. |  |  |
| `object_stop_ahead` | Тоқтаңыз. Алда {what}. | Стоп. {what} впереди. | Stop. {what} ahead. |  |  |
| `object_stop_unplaced` | Тоқтаңыз. Жақын жерде {what}. | Стоп. {what} рядом. | Stop. {what} nearby. |  |  |
| `object_side_left` | Сол жақта {what}. | Слева {what}. | {what} on the left. |  |  |
| `object_side_right` | Оң жақта {what}. | Справа {what}. | {what} on the right. |  |  |
| `object_side_ahead` | Алда {what}. | Впереди {what}. | {what} ahead. |  |  |
| `object_approaching_left` | Сол жақтан {what} жақындап келеді. | {what} приближается слева. | {what} approaching from the left. |  |  |
| `object_approaching_right` | Оң жақтан {what} жақындап келеді. | {what} приближается справа. | {what} approaching from the right. |  |  |
| `object_approaching_ahead` | Алдыңыздан {what} жақындап келеді. | {what} приближается спереди. | {what} approaching ahead. |  |  |
| `alert_stop_short_left` | Тоқтаңыз, сол жақта. | Стоп, слева. | Stop, left. |  |  |
| `alert_stop_short_right` | Тоқтаңыз, оң жақта. | Стоп, справа. | Stop, right. |  |  |
| `alert_stop_short_ahead` | Тоқтаңыз, алда. | Стоп, впереди. | Stop, ahead. |  |  |
| `alert_stop_short_unplaced` | Тоқтаңыз. | Стоп. | Stop. |  |  |
| `alert_side_short_left` | Сол жақта. | Слева. | Left. |  |  |
| `alert_side_short_right` | Оң жақта. | Справа. | Right. |  |  |
| `alert_side_short_ahead` | Алда. | Впереди. | Ahead. |  |  |
| `alert_approaching_short_left` | Сол жақтан жақындап келеді. | Приближается слева. | Approaching, left. |  |  |
| `alert_approaching_short_right` | Оң жақтан жақындап келеді. | Приближается справа. | Approaching, right. |  |  |
| `alert_approaching_short_ahead` | Алдыңыздан жақындап келеді. | Приближается спереди. | Approaching, ahead. |  |  |
| `alert_what_person` | адам | человек | person |  |  |
| `alert_what_bicycle` | велосипед | велосипед | bicycle |  |  |
| `alert_what_motorcycle` | мотоцикл | мотоцикл | motorcycle |  |  |
| `alert_what_vehicle` | көлік | машина | vehicle |  |  |
| `alert_what_dog` | ит | собака | dog |  |  |
| `alert_what_something` | бір нәрсе | что-то | something |  |  |
| `hazard_near_field` | Камераның астында нысан. | Объект под камерой. | Object below camera. |  |  |
| `hazard_detection_resumed` | Кедергілерді анықтау қайта қосылды. | Обнаружение препятствий возобновлено. | Hazard detection resumed. |  |  |
| `hazard_stairs_down_minimal` | Баспалдақ. Тоқта. | Лестница. Стоп. | Stairs. Stop. |  |  |
| `hazard_overhead_minimal` | Кедергі. Тоқта. | Препятствие. Стоп. | Obstacle. Stop. |  |  |

## What Bagdar can and cannot see

| Key | Kazakh | Russian | English | OK? | Better wording |
| --- | --- | --- | --- | --- | --- |
| `spatial_stop_sensing_unavailable` | Тоқтаңыз. Айналаны бағалай алмаймын. | Стоп. Не могу оценить обстановку. | Stop. I can’t assess your surroundings. |  |  |
| `observation_camera_unavailable` | Камера қолжетімсіз. | Камера недоступна. | Camera unavailable. |  |  |
| `observation_camera_image_unavailable` | Камерадағы көрініс шолуға жарамай тұр. | Изображение с камеры не подходит для осмотра. | I can’t use the camera image. |  |  |
| `observation_camera_limited` | Камерадағы көрініс арқылы айналаны бағалау қиын. | По изображению с камеры трудно оценить обстановку. | It’s hard to assess your surroundings from the camera image. |  |  |
| `observation_objects_unavailable` | Қазір заттарды тани алмаймын. | Сейчас не могу распознавать предметы. | I can’t recognize objects right now. |  |  |
| `observation_objects_limited` | Кей заттарды байқамай қалуым мүмкін. | Могу пропустить некоторые предметы. | I may miss some objects. |  |  |
| `observation_depth_unavailable` | Қазір ненің жақын, ненің алыс екенін анықтай алмаймын. | Сейчас не могу определить, что ближе, а что дальше. | I can’t tell what’s nearer or farther right now. |  |  |
| `observation_depth_limited` | Жақын мен алысты ажыратуда қателесуім мүмкін. | Могу ошибиться в том, что ближе, а что дальше. | I may get it wrong when judging what’s nearer or farther. |  |  |
| `observation_depth_paused` | Тереңдікті бағалау уақытша тоқтады. | Оценка глубины на паузе. | Depth estimation is paused. |  |  |
| `observation_geometry_limited` | Жер бетін және кедергілерді бағалауда қателесуім мүмкін. | Могу ошибиться при оценке поверхности и препятствий. | I may misjudge surfaces or obstacles. |  |  |
| `depth_unavailable` | Тереңдікті анықтау қолжетімсіз. | Обнаружение глубины недоступно. | Depth detection unavailable. |  |  |
| `depth_session_disabled` | Қателерге байланысты тереңдікті анықтау өшірілді. Қайта іске қосылғанша саты мен бордюр хабарланбайды. Абай болыңыз. | Обнаружение глубины отключено из-за ошибок. Лестницы и бордюры не объявляются до перезапуска. Идите осторожно. | Depth detection disabled due to repeated errors. Stairs and curbs will not be announced until you restart the app. Walk with care |  |  |
| `depth_paused_explicit` | Саты мен бордюрді анықтау уақытша тоқтатылды. | Обнаружение лестниц и бордюров приостановлено. | Stair and curb detection are paused. |  |  |
| `depth_degraded` | Тереңдік сапасы төмендеді. Кедергілерге көбірек назар аударыңыз. | Качество глубины снизилось. Внимательнее к препятствиям. | Depth quality degraded. Pay extra attention. |  |  |
| `depth_recovered` | Тереңдік сапасы қалпына келді. | Качество глубины восстановлено. | Depth quality recovered. |  |  |
| `depth_quality_low` | Тереңдік сапасы төмен. MiDaS-ке ауысып жатырмын. | Качество глубины низкое. Перехожу на MiDaS. | Depth quality low. Switching to MiDaS. |  |  |

## Camera

| Key | Kazakh | Russian | English | OK? | Better wording |
| --- | --- | --- | --- | --- | --- |
| `camera_unavailable` | Камера қолжетімсіз. | Камера недоступна. | Camera unavailable. |  |  |
| `camera_not_found` | Камера табылмады | Камера не найдена | Camera not found |  |  |
| `camera_started` | Камера қосылды | Камера запущена | Camera started |  |  |
| `camera_reinit` | Камера қайта қосылуда. Күтіңіз. | Камера перезапускается. Подождите. | Camera restarting. Please wait. |  |  |
| `camera_blocked` | Камера бұғатталған. Объективті тексеріңіз. | Камера заблокирована. Проверьте объектив. | Camera blocked. Check the lens. |  |  |
| `camera_ae_transition` | Камера жарыққа бейімделуде. Сақ болыңыз. | Камера адаптируется к свету. Будьте осторожны. | Camera adjusting to light. Be careful. |  |  |
| `camera_frozen` | Назар аударыңыз, камера кескіні тұрып қалды. Қосымшаны қайта іске қосыңыз. | Внимание, изображение с камеры не меняется. Перезапустите приложение. | Warning, camera image is frozen. Restart app. |  |  |
| `camera_stalled` | Камера тоқтады. Тоқтаңыз, қолданбаны тексеріңіз. | Камера замолчала. Остановитесь, проверьте приложение. | Camera stalled. Stop and check the app. |  |  |
| `camera_resumed` | Камера қайта жұмыс істеп тұр. | Камера снова работает. | Camera functioning again. |  |  |
| `camera_screen_semantics` | Bagdar камера экраны. Бір тию — қысқаша күй ақпараты. Қос тию — баптаулар. Саусақты ұстау — дауыстық команда. Жоғары сырғыту — анықтама. Төмен сырғыту — экран пердесі. Екі саусақпен бір жарым секунд — шұғыл SOS. | Экран камеры Bagdar. Один тап — быстрый статус. Двойной тап — настройки. Удержание пальца — голосовая команда. Свайп вверх — справка. Свайп вниз — экранная шторка. Два пальца на полторы секунды — экстренный вызов SOS. | Bagdar camera screen. Single tap — quick status. Double tap — settings. Long press — voice command. Swipe up — help. Swipe down — screen curtain. Two fingers for one and a half seconds — emergency SOS. |  |  |
| `camera_screen_semantics_classic` | Bagdar камера экраны. Бір тию — қысқаша күй ақпараты. Қос тию — баптаулар. Саусақты ұстау — дауыстық команда. Жоғары сырғыту — экран пердесі. Төмен сырғыту — анықтама. Екі саусақпен бір жарым секунд — шұғыл SOS. | Экран камеры Bagdar. Один тап — быстрый статус. Двойной тап — настройки. Удержание пальца — голосовая команда. Свайп вверх — экранная шторка. Свайп вниз — справка. Два пальца на полторы секунды — экстренный вызов SOS. | Bagdar camera screen. Single tap — quick status. Double tap — settings. Long press — voice command. Swipe up — screen curtain. Swipe down — help. Two fingers for one and a half seconds — emergency SOS. |  |  |
| `camera_perm_title` | Камераға рұқсат жоқ | Нет доступа к камере | No camera access |  |  |
| `camera_perm_body` | Bagdar жұмысы үшін камера қажет. Баптауларды ашып, камераға рұқсат беріңіз. | Камера необходима для работы Bagdar. Откройте Настройки и разрешите доступ к камере. | Camera is required for Bagdar to work. Please go to Settings and allow camera. |  |  |
| `camera_perm_blind_intro` | Камера жүйеде тыйылған. Қос тию — телефон баптауларын ашу. Бір тию — болдырмау. | Камера запрещена системой. Двойной тап — открыть настройки телефона. Один тап — отменить. | Camera is blocked by the system. Double tap to open phone settings. Single tap to cancel. |  |  |
| `camera_perm_denied_retry` | Камераға рұқсат берілмеді. Бұл рұқсатсыз Bagdar кедергіні көрмейді. Қос тию — қайталау. | Доступ к камере отклонён. Без этого Bagdar не видит препятствий. Двойной тап — попробовать снова. | Camera access was denied. Without it Bagdar cannot see obstacles. Double tap to try again. |  |  |
| `camera_blocked_minimal` | Камера жабық. | Камера закрыта. | Camera blocked. |  |  |

Send the filled form back, or a photo of it. Each change goes into `lib/models/strings.dart` and the
policy table, with the reviewer named in the commit only if they agree.
