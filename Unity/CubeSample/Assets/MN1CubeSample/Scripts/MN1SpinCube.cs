// キューブのサンプル：キューブを回転させる。速さと大きさは、設定画面（MN1CubeSettings）から変更できる。
using UnityEngine;

namespace MN1CubeSample
{
    public sealed class MN1SpinCube : MonoBehaviour
    {
        [Tooltip("1 秒あたりの回転（度）")]
        public Vector3 DegreesPerSecond = new Vector3(18f, 40f, 0f);
        [Tooltip("上下にゆれる幅")]
        public float Bob = 0.15f;

        /// 設定画面から変更する値（すべてのキューブに共通）
        public static float SpeedScale = 1f;
        public static float SizeScale = 1f;
        public static bool Paused;

        private Vector3 _start, _size;

        private void Awake()
        {
            _start = transform.localPosition;
            _size = transform.localScale;
            // iPhone・iPad では、目標を決めないと 30 fps に抑えられる
            if (Application.targetFrameRate <= 0) Application.targetFrameRate = 60;
        }

        private void Update()
        {
            transform.localScale = _size * SizeScale;
            if (Paused) return;
            transform.Rotate(DegreesPerSecond * (SpeedScale * Time.deltaTime), Space.World);
            transform.localPosition = _start + Vector3.up * (Mathf.Sin(Time.time * 1.3f) * Bob);
        }
    }
}
