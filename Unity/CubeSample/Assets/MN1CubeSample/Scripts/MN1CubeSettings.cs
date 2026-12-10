// キューブのサンプルの設定画面。
// ELF-MN1 を使うアプリは 2 画面構成になる：立体映像は Display 1（ELF-MN1）、操作する UI は Display 0（メインディスプレイ）。
// このスクリプトは、Display 0 に設定パネルとプレビューを表示する。UI はすべてコードで組み立てるので、Prefab やフォントのアセットは要らない。
using System.Collections.Generic;
using System.Reflection;
using UnityEngine;
using UnityEngine.Rendering;
using UnityEngine.EventSystems;
using UnityEngine.UI;

namespace MN1CubeSample
{
    public sealed class MN1CubeSettings : MonoBehaviour
    {
        const float PanelWidth = 0.36f;   // ウィンドウの幅に対する、設定パネルの幅の割合
        const string SpeedKey = "MN1Cube.Speed", SizeKey = "MN1Cube.Size", ColorKey = "MN1Cube.Color", StereoKey = "MN1Cube.Stereo";

        static readonly Color Back = new Color(0.07f, 0.08f, 0.10f);
        static readonly Color Panel = new Color(0.12f, 0.13f, 0.16f);
        static readonly Color Track = new Color(0.25f, 0.27f, 0.32f);
        static readonly Color Accent = new Color(0.20f, 0.62f, 0.95f);
        static readonly Color Ink = new Color(0.93f, 0.94f, 0.96f);
        static readonly Color Muted = new Color(0.62f, 0.66f, 0.72f);
        static readonly Color[] CubeColors = { new Color(0.20f, 0.62f, 0.95f), new Color(0.98f, 0.55f, 0.20f), new Color(0.45f, 0.85f, 0.45f) };
        static readonly string[] ColorNames = { "青", "オレンジ", "緑" };

        private Font _font;
        private Renderer _mainCube;
        private Slider _speed, _size;
        private Text _speedValue, _sizeValue, _status, _pause;
        private readonly Image[] _colorButtons = new Image[3];
        private readonly Image[] _stereoButtons = new Image[2];
        private int _color;
        private bool _stereo = true;
        private Camera _leftEye, _rightEye;
        private int _rightEyeMask;
        private Component _manager;
        private PropertyInfo _connected;
        private float _nextStatus;
        private float _nextCameraSearch;

        private void Start()
        {
            _font = LoadFont();
            foreach (var cube in FindObjectsByType<MN1SpinCube>(FindObjectsSortMode.None))
            {
                if (cube.name == "Cube") _mainCube = cube.GetComponent<Renderer>();
            }
            // 保存した値は、スライダーを作る前に読む（スライダーに値を入れると Apply が呼ばれ、もう一方の値が上書き保存されるため）
            var speed = PlayerPrefs.GetFloat(SpeedKey, 1f);
            var size = PlayerPrefs.GetFloat(SizeKey, 1f);
            var color = PlayerPrefs.GetInt(ColorKey, 0);
            var stereo = PlayerPrefs.GetInt(StereoKey, 1) != 0;
            BuildCameras();
            BuildPanel();
            _speed.SetValueWithoutNotify(speed);
            _size.SetValueWithoutNotify(size);
            SetColor(color);
            SetStereo(stereo);
            Apply();
            _pause.text = MN1SpinCube.Paused ? "回転を再開" : "回転を停止";
            RenderPipelineManager.endContextRendering += CopyLeftEyeToRightEye;
        }

        private void OnDestroy()
        {
            RenderPipelineManager.endContextRendering -= CopyLeftEyeToRightEye;
        }

        private void Update()
        {
            if (KeyPressed(' ')) TogglePause();
            if (KeyPressed('v')) SetStereo(!_stereo);
            ScrollPanel();
            ReleaseKeyboardFromPanel();
            if (Time.unscaledTime < _nextStatus) return;
            _nextStatus = Time.unscaledTime + 0.5f;
            _status.text = IsConnected() ? "ELF-MN1：接続済み" : "ELF-MN1：未接続";
            _status.color = IsConnected() ? CubeColors[2] : CubeColors[1];
        }

        // MARK: 設定の反映

        private void Apply()
        {
            MN1SpinCube.SpeedScale = _speed.value;
            MN1SpinCube.SizeScale = _size.value;
            _speedValue.text = _speed.value.ToString("0.0") + " 倍";
            _sizeValue.text = _size.value.ToString("0.00") + " 倍";
            PlayerPrefs.SetFloat(SpeedKey, _speed.value);
            PlayerPrefs.SetFloat(SizeKey, _size.value);
        }

        private void SetColor(int index)
        {
            _color = Mathf.Clamp(index, 0, CubeColors.Length - 1);
            if (_mainCube != null) _mainCube.material.color = CubeColors[_color];
            for (var i = 0; i < _colorButtons.Length; i++)
            {
                _colorButtons[i].color = i == _color ? CubeColors[i] : Color.Lerp(CubeColors[i], Panel, 0.65f);
            }
            PlayerPrefs.SetInt(ColorKey, _color);
        }

        private void TogglePause()
        {
            MN1SpinCube.Paused = !MN1SpinCube.Paused;
            _pause.text = MN1SpinCube.Paused ? "回転を再開" : "回転を停止";
        }

        private void ResetAll()
        {
            _speed.value = 1f;
            _size.value = 1f;
            SetColor(0);
            SetStereo(true);
            if (MN1SpinCube.Paused) TogglePause();
        }

        // MARK: マウスのホイール
        //
        // 設定パネルは、ウィンドウに入りきらないとき（ウィンドウを縦に短く・横に狭くしたとき）、ホイールでスクロールする。
        // ホイールの量はここで読んで、パネルの中身を動かす（uGUI の ScrollRect にホイールを任せると、Mac 上の iOS アプリでは
        // 入力の作りによって届かないことがあるため。ScrollRect は、ドラッグでのスクロールと、範囲の制限に使う）。

        const float WheelStep = 48f;   // 1 目盛りで動かす量（基準の 1280×720 での点）

        private ScrollRect _scroll;
        private RectTransform _panelRect;

        private void ScrollPanel()
        {
            if (_scroll == null || !ReadWheel(out var wheel, out var pointer)) return;
            if (!RectTransformUtility.RectangleContainsScreenPoint(_panelRect, pointer, null)) return;
            var content = _scroll.content;
            var room = content.rect.height - _scroll.viewport.rect.height;
            if (room <= 0f) return;   // 入りきっている
            _scroll.StopMovement();
            var y = Mathf.Clamp(content.anchoredPosition.y - Mathf.Clamp(wheel, -5f, 5f) * WheelStep, 0f, room);
            content.anchoredPosition = new Vector2(content.anchoredPosition.x, y);
        }

        // MARK: キーボードは操作パネルに取られない
        //
        // uGUI は、クリックしたボタンやスライダーを「選択中」のまま残し、矢印キーで値を変え、スペースやリターンで押す。
        // このアプリのキーボードは、遊ぶ操作（スペースで回転の停止、V で立体視）のためのもの。パネルは、マウスで操作したあと
        // キーボードの入力を受けないようにする：キー操作を UI へ送らず（矢印・スペース・リターン）、マウスのボタンを離したら選択を外す。

        private void ReleaseKeyboardFromPanel()
        {
            var events = EventSystem.current;
            if (events == null) return;
            events.sendNavigationEvents = false;
            var selected = events.currentSelectedGameObject;
            if (selected != null && _panelRect != null && selected.transform.IsChildOf(_panelRect) && !PointerHeld())
                events.SetSelectedGameObject(null);
        }

        /// マウスのボタンか、画面に触れている指があるか（スライダーをドラッグしている間は、選択を外さない）。
        static bool PointerHeld()
        {
#if ENABLE_INPUT_SYSTEM
            var mouse = UnityEngine.InputSystem.Mouse.current;
            if (mouse != null && mouse.leftButton.isPressed) return true;
            var touch = UnityEngine.InputSystem.Touchscreen.current;
            if (touch != null && touch.primaryTouch.press.isPressed) return true;
#endif
#if ENABLE_LEGACY_INPUT_MANAGER
            if (Input.GetMouseButton(0) || Input.touchCount > 0) return true;
#endif
            return false;
        }

        /// このフレームのホイールの量（目盛りの数。上・右が正）と、ポインターの位置（画面の画素）。回していなければ false。
        static bool ReadWheel(out float wheel, out Vector2 pointer)
        {
            wheel = 0f;
            pointer = Vector2.zero;
#if ENABLE_LEGACY_INPUT_MANAGER
            var legacy = Input.mouseScrollDelta;
            wheel = Mathf.Abs(legacy.y) >= Mathf.Abs(legacy.x) ? legacy.y : legacy.x;
            pointer = Input.mousePosition;
#endif
#if ENABLE_INPUT_SYSTEM
            var mouse = UnityEngine.InputSystem.Mouse.current;
            if (Mathf.Approximately(wheel, 0f) && mouse != null)
            {
                // 入力システムは、1 目盛りを 120 として返す環境がある。目盛りの数にそろえる
                var scroll = mouse.scroll.ReadValue();
                var raw = Mathf.Abs(scroll.y) >= Mathf.Abs(scroll.x) ? scroll.y : scroll.x;
                wheel = Mathf.Abs(raw) >= 60f ? raw / 120f : raw;
                pointer = mouse.position.ReadValue();
            }
#endif
            return !Mathf.Approximately(wheel, 0f);
        }

        static bool KeyPressed(char key)
        {
#if ENABLE_INPUT_SYSTEM
            var keyboard = UnityEngine.InputSystem.Keyboard.current;
            if (keyboard == null) return false;
            return (key == ' ' ? keyboard.spaceKey : keyboard.vKey).wasPressedThisFrame;
#else
            return Input.GetKeyDown(key == ' ' ? KeyCode.Space : KeyCode.V);
#endif
        }

        // MARK: 立体視のオン・オフ
        //
        // 立体視をオフにすると、左目用の画像を右目用にも使う。ELF-MN1 には 1 枚の平面の画像が表示される（視点の追従は続く）。
        // Sony のプラグインは変更しない。左右の目のカメラ（LeftEyeCamera・RightEyeCamera）がそれぞれの RenderTexture に描画したあと、
        // 左目の RenderTexture を右目の RenderTexture にコピーする。Sony のプラグインはフレームの最後に左右の画像を合成するので、
        // 合成の前にコピーが終わる。

        private void SetStereo(bool stereo)
        {
            if (!stereo && GraphicsSettings.currentRenderPipeline == null)
            {
                // 左目の画像を写す合図（endContextRendering）は、URP などの SRP でしか来ない。来ないままオフにすると、右目が空になる
                Debug.LogWarning("[MN1Cube] 立体視のオフは、URP（Scriptable Render Pipeline）を使うプロジェクトでだけ使えます");
                stereo = true;
            }
            _stereo = stereo;
            PlayerPrefs.SetInt(StereoKey, stereo ? 1 : 0);
            _stereoButtons[0].color = stereo ? Accent : Track;
            _stereoButtons[1].color = stereo ? Track : Accent;
            if (FindEyeCameras()) _rightEye.cullingMask = stereo ? _rightEyeMask : 0;  // オフの間は、右目の描画を省く
        }

        private bool FindEyeCameras()
        {
            if (_leftEye != null && _rightEye != null) return true;
            // 目のカメラは、ELF-MN1 に接続したときに作られる。無い間は、0.5 秒に 1 回だけ探す（描画のたびに全部のカメラを調べない）
            if (Time.unscaledTime < _nextCameraSearch) return false;
            _nextCameraSearch = Time.unscaledTime + 0.5f;
            _leftEye = _rightEye = null;
            foreach (var camera in FindObjectsByType<Camera>(FindObjectsInactive.Include, FindObjectsSortMode.None))
            {
                if (camera.targetTexture == null) continue;
                if (camera.name.StartsWith("LeftEyeCamera")) _leftEye = camera;
                else if (camera.name.StartsWith("RightEyeCamera")) _rightEye = camera;
            }
            if (_rightEye != null) _rightEyeMask = _rightEye.cullingMask;
            return _leftEye != null && _rightEye != null;
        }

        private void CopyLeftEyeToRightEye(ScriptableRenderContext context, List<Camera> cameras)
        {
            if (_stereo) return;
            if (!FindEyeCameras()) return;
            if (_rightEye.cullingMask != 0) _rightEye.cullingMask = 0;  // 接続し直してカメラが作り直されたとき
            // Graphics.Blit は、描画先（RenderTexture.active）をコピー先に切り替えたままにする。元に戻さないと、
            // このあとに描かれる Display 1 の Canvas（Sony のプラグインが立体映像を表示する所）が画面に出ず、ELF-MN1 が真っ黒になる
            var active = RenderTexture.active;
            Graphics.Blit(_leftEye.targetTexture, _rightEye.targetTexture);
            RenderTexture.active = active;
        }

        // Sony のプラグインの型を直接は参照しない（プラグインが無くても、このファイルがコンパイルできるように）。
        private bool IsConnected()
        {
            if (_manager == null)
            {
                foreach (var behaviour in FindObjectsByType<MonoBehaviour>(FindObjectsSortMode.None))
                {
                    if (behaviour == null || behaviour.GetType().Name != "PortraitSRDManager") continue;
                    _manager = behaviour;
                    _connected = behaviour.GetType().GetProperty("IsConnectionActive", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
                }
            }
            if (_manager == null || _connected == null) return false;
            try { return (bool)_connected.GetValue(_manager); } catch { return false; }
        }

        // MARK: Display 0 のカメラ

        private void BuildCameras()
        {
            // ウィンドウ全体を塗るカメラ
            var back = new GameObject("Settings Background Camera").AddComponent<Camera>();
            back.targetDisplay = 0;
            back.clearFlags = CameraClearFlags.SolidColor;
            back.backgroundColor = Back;
            back.cullingMask = 0;
            back.depth = -20;

            // プレビュー：パネルの右側に、キューブを正面から映す（立体ではない）
            var preview = new GameObject("Settings Preview Camera").AddComponent<Camera>();
            preview.targetDisplay = 0;
            preview.clearFlags = CameraClearFlags.SolidColor;
            preview.backgroundColor = Back;
            preview.depth = -10;
            preview.rect = new Rect(PanelWidth, 0f, 1f - PanelWidth, 1f);
            preview.fieldOfView = 34f;
            preview.transform.position = new Vector3(0f, 2.7f, -9.5f);
        }

        // MARK: 設定パネル（uGUI）

        private void BuildPanel()
        {
            var canvasObject = new GameObject("Settings Canvas", typeof(Canvas), typeof(CanvasScaler), typeof(GraphicRaycaster));
            var canvas = canvasObject.GetComponent<Canvas>();
            canvas.renderMode = RenderMode.ScreenSpaceOverlay;
            canvas.targetDisplay = 0;   // 操作する UI は Display 0 に置く
            var scaler = canvasObject.GetComponent<CanvasScaler>();
            scaler.uiScaleMode = CanvasScaler.ScaleMode.ScaleWithScreenSize;
            scaler.referenceResolution = new Vector2(1280f, 720f);
            scaler.matchWidthOrHeight = 1f;

            if (FindAnyObjectByType<EventSystem>() == null)
            {
                var eventSystem = new GameObject("EventSystem", typeof(EventSystem));
#if ENABLE_INPUT_SYSTEM
                eventSystem.AddComponent<UnityEngine.InputSystem.UI.InputSystemUIInputModule>();
#else
                eventSystem.AddComponent<StandaloneInputModule>();
#endif
            }

            // パネル（背景）の中に、見える範囲（Viewport）と中身（Content）。中身が入りきらないときはスクロールする
            _panelRect = NewRect("Panel", canvasObject.transform);
            _panelRect.anchorMin = Vector2.zero;
            _panelRect.anchorMax = new Vector2(PanelWidth, 1f);
            _panelRect.offsetMin = _panelRect.offsetMax = Vector2.zero;
            _panelRect.gameObject.AddComponent<Image>().color = Panel;
            var viewport = NewRect("Viewport", _panelRect);
            Stretch(viewport);
            viewport.gameObject.AddComponent<RectMask2D>();
            var panel = NewRect("Content", viewport);
            panel.anchorMin = new Vector2(0f, 1f);
            panel.anchorMax = new Vector2(1f, 1f);
            panel.pivot = new Vector2(0.5f, 1f);
            panel.offsetMin = panel.offsetMax = Vector2.zero;
            panel.gameObject.AddComponent<ContentSizeFitter>().verticalFit = ContentSizeFitter.FitMode.PreferredSize;
            _scroll = _panelRect.gameObject.AddComponent<ScrollRect>();
            _scroll.viewport = viewport;
            _scroll.content = panel;
            _scroll.horizontal = false;
            _scroll.vertical = true;
            _scroll.movementType = ScrollRect.MovementType.Clamped;
            _scroll.scrollSensitivity = 0f;   // ホイールは ScrollPanel で扱う（2 重に動かさない）
            _scroll.inertia = false;
            var layout = panel.gameObject.AddComponent<VerticalLayoutGroup>();
            layout.padding = new RectOffset(32, 32, 32, 32);
            layout.spacing = 10f;
            layout.childControlWidth = layout.childControlHeight = true;
            layout.childForceExpandWidth = true;
            layout.childForceExpandHeight = false;

            Label(panel, "MN1 Cube Sample", 34, Ink, 44f, FontStyle.Bold);
            Label(panel, "このウィンドウは Display 0 です。立体映像は ELF-MN1（Display 1）に表示されます。", 18, Muted, 56f);
            _status = Label(panel, "ELF-MN1：未接続", 20, CubeColors[1], 32f, FontStyle.Bold);

            Heading(panel, "立体視");
            var stereoRow = ButtonRow(panel);
            _stereoButtons[0] = MakeButton(stereoRow, "オン", Accent, Ink, () => SetStereo(true), out _);
            _stereoButtons[1] = MakeButton(stereoRow, "オフ", Track, Ink, () => SetStereo(false), out _);

            _speedValue = Heading(panel, "回転の速さ");
            _speed = MakeSlider(panel, 0f, 3f);
            _sizeValue = Heading(panel, "大きさ");
            _size = MakeSlider(panel, 0.5f, 1.5f);
            _speed.onValueChanged.AddListener(_ => Apply());
            _size.onValueChanged.AddListener(_ => Apply());

            Heading(panel, "色");
            var row = ButtonRow(panel);
            for (var i = 0; i < CubeColors.Length; i++)
            {
                var index = i;
                _colorButtons[i] = MakeButton(row, ColorNames[i], CubeColors[i], Color.black, () => SetColor(index), out _);
            }

            Space(panel, 6f);
            var actions = ButtonRow(panel);
            MakeButton(actions, "回転を停止", Track, Ink, TogglePause, out _pause);
            MakeButton(actions, "リセット", Track, Ink, ResetAll, out _);
            Label(panel, "スペースキー：回転の停止・再開\nVキー：立体視のオン・オフ\nパネルが入りきらないときは、マウスのホイールでスクロールできます。", 16, Muted, 72f);
        }

        static RectTransform NewRect(string name, Transform parent)
        {
            var rect = new GameObject(name, typeof(RectTransform)).GetComponent<RectTransform>();
            rect.SetParent(parent, false);
            return rect;
        }

        private Text Label(Transform parent, string text, int size, Color color, float height, FontStyle style = FontStyle.Normal)
        {
            var label = NewRect("Label", parent).gameObject.AddComponent<Text>();
            label.font = _font;
            label.text = text;
            label.fontSize = size;
            label.fontStyle = style;
            label.color = color;
            label.alignment = TextAnchor.UpperLeft;
            label.horizontalOverflow = HorizontalWrapMode.Wrap;
            label.verticalOverflow = VerticalWrapMode.Overflow;
            label.raycastTarget = false;
            label.gameObject.AddComponent<LayoutElement>().preferredHeight = height;
            return label;
        }

        // 見出しと、右寄せの値
        private Text Heading(Transform parent, string title)
        {
            var row = NewRect("Heading", parent);
            row.gameObject.AddComponent<LayoutElement>().preferredHeight = 28f;
            var name = Label(row, title, 20, Ink, 28f);
            Stretch(name.rectTransform);
            var value = Label(row, "", 20, Muted, 28f);
            Stretch(value.rectTransform);
            value.alignment = TextAnchor.UpperRight;
            return value;
        }

        // ボタンを横に並べる行
        static RectTransform ButtonRow(Transform parent)
        {
            var row = NewRect("Buttons", parent);
            row.gameObject.AddComponent<LayoutElement>().preferredHeight = 46f;
            var layout = row.gameObject.AddComponent<HorizontalLayoutGroup>();
            layout.spacing = 10f;
            layout.childControlWidth = layout.childControlHeight = true;
            layout.childForceExpandWidth = layout.childForceExpandHeight = true;
            return row;
        }

        static void Stretch(RectTransform rect)
        {
            rect.anchorMin = Vector2.zero;
            rect.anchorMax = Vector2.one;
            rect.offsetMin = rect.offsetMax = Vector2.zero;
        }

        static void Space(Transform parent, float height)
        {
            NewRect("Space", parent).gameObject.AddComponent<LayoutElement>().preferredHeight = height;
        }

        static Slider MakeSlider(Transform parent, float min, float max)
        {
            var root = NewRect("Slider", parent);
            root.gameObject.AddComponent<LayoutElement>().preferredHeight = 36f;
            var slider = root.gameObject.AddComponent<Slider>();

            var track = NewRect("Track", root);
            track.anchorMin = new Vector2(0f, 0.38f);
            track.anchorMax = new Vector2(1f, 0.62f);
            track.offsetMin = track.offsetMax = Vector2.zero;
            track.gameObject.AddComponent<Image>().color = Track;

            var fillArea = NewRect("Fill Area", root);
            fillArea.anchorMin = new Vector2(0f, 0.38f);
            fillArea.anchorMax = new Vector2(1f, 0.62f);
            fillArea.offsetMin = fillArea.offsetMax = Vector2.zero;
            var fill = NewRect("Fill", fillArea);
            fill.offsetMin = fill.offsetMax = Vector2.zero;
            fill.gameObject.AddComponent<Image>().color = Accent;

            var handleArea = NewRect("Handle Area", root);
            Stretch(handleArea);
            handleArea.offsetMin = new Vector2(12f, 0f);
            handleArea.offsetMax = new Vector2(-12f, 0f);
            var handle = NewRect("Handle", handleArea);
            handle.sizeDelta = new Vector2(24f, 0f);
            var knob = handle.gameObject.AddComponent<Image>();
            knob.color = Ink;

            slider.fillRect = fill;
            slider.handleRect = handle;
            slider.targetGraphic = knob;
            slider.direction = Slider.Direction.LeftToRight;
            slider.minValue = min;
            slider.maxValue = max;
            return slider;
        }

        private Image MakeButton(Transform parent, string title, Color background, Color ink, UnityEngine.Events.UnityAction onClick, out Text label)
        {
            var root = NewRect("Button", parent);
            root.gameObject.AddComponent<LayoutElement>();
            var image = root.gameObject.AddComponent<Image>();
            image.color = background;
            var button = root.gameObject.AddComponent<Button>();
            button.targetGraphic = image;
            button.onClick.AddListener(onClick);
            label = Label(root, title, 20, ink, 28f);
            Destroy(label.GetComponent<LayoutElement>());
            Stretch(label.rectTransform);
            label.alignment = TextAnchor.MiddleCenter;
            return image;
        }

        // 日本語を表示できる OS のフォントを使う。見つからなければ Unity の組み込みフォント。
        static Font LoadFont()
        {
            try
            {
                var font = Font.CreateDynamicFontFromOSFont(new[] { "Hiragino Sans", "Hiragino Kaku Gothic ProN", "Yu Gothic UI", "Meiryo", "Noto Sans CJK JP", "Arial" }, 24);
                if (font != null) return font;
            }
            catch (System.Exception)
            {
                // 下の組み込みフォントを使う
            }
            return Resources.GetBuiltinResource<Font>("LegacyRuntime.ttf");
        }
    }
}
