# 新图标分层素材（Icon Composer 用）

- 01-plate.svg：底板渐变层（也可不用本层，直接在 icon.json 的 fill 填
  sRGB #7C86F6 → #5F6BEC 的对角渐变，圆角由系统形状裁切）。
- 02-screen.svg：屏幕轮廓，圆角矩形描边 60px，右下角留缺口。
- 03-person.svg：人像剪影，叠在缺口处，与断口留 ~100px 空隙露底板色。
- preview.svg：合成预览（不参与导入）。

Apple 现成素材：SF Symbols 的 `person.fill`（头肩剪影）与 `rectangle`
（圆角矩形描边）可作替代 glyph，SF Symbols App 里可导出 SVG/PDF；
但"缺口 + 人像叠压"的组合没有现成资产，断口需自绘路径。
