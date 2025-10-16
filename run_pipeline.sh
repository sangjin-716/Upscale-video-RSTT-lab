#!/usr/bin/env bash
set -euo pipefail

## ---------- 사전 점검 ----------
command -v ffmpeg  >/dev/null 2>&1 || { echo "[ERR] ffmpeg not found";  exit 1; }
command -v ffprobe >/dev/null 2>&1 || { echo "[ERR] ffprobe not found"; exit 1; }
[[ -x ./upscale ]] || { echo "[ERR] ./upscale not executable"; exit 1; }

## ---------- 사용자 입력 ----------
# 사용법: ./run_pipeline.sh data/hr/input_gt.mp4 4 [RUN_ID]
HR_MP4="${1:-data/hr/input_gt.mp4}"     # GT(HR) mp4
SCALE="${2:-4}"                         # 다운샘플 배수 (4 -> 1/4)
RUN_ID="${3:-$(date +%Y%m%d_%H%M%S)}"   # 실험 식별자

## ---------- 경로 세팅 ----------
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR="$ROOT_DIR/data"
RUN_DIR="$ROOT_DIR/runs/$RUN_ID"
LR_MP4="$DATA_DIR/lr/$(basename "${HR_MP4%.mp4}")_lr_x${SCALE}.mp4"

GT_FRAMES_DIR="$DATA_DIR/frames_gt/$RUN_ID"
LR_FRAMES_DIR="$DATA_DIR/frames_lr/$RUN_ID"

OUT_S="$RUN_DIR/rstt_s"
OUT_M="$RUN_DIR/rstt_m"
OUT_L="$RUN_DIR/rstt_l"

mkdir -p "$DATA_DIR/hr" "$DATA_DIR/lr" "$DATA_DIR/frames_gt" "$DATA_DIR/frames_lr"
mkdir -p "$OUT_S/frames" "$OUT_S/video" "$OUT_M/frames" "$OUT_M/video" "$OUT_L/frames" "$OUT_L/video"
mkdir -p "$ROOT_DIR/eval/reports"

## ---------- 유틸 ----------
normalize_frames_dir () {
  local dir="$1"
  if ! ls "$dir"/* 1>/dev/null 2>&1; then return 0; fi
  if ! ls "$dir"/*.png 1>/dev/null 2>&1 && ls "$dir"/*.jpg 1>/dev/null 2>&1; then
    echo "[INFO] JPG -> PNG convert in $dir"
    ffmpeg -y -pattern_type glob -i "$dir/*.jpg" "$dir/%06d.png"
    rm -f "$dir"/*.jpg
  fi
  if ls "$dir"/*.png 1>/dev/null 2>&1; then
    echo "[INFO] Normalize filenames in $dir"
    local tmp="$dir/.renum_tmp"
    mkdir -p "$tmp"
    local i=1
    for f in $(ls "$dir"/*.png | sort); do
      printf -v new "%s/%06d.png" "$tmp" "$i"
      cp -f "$f" "$new"
      i=$((i+1))
    done
    rm -f "$dir"/*.png
    mv "$tmp"/* "$dir"/
    rmdir "$tmp"
  fi
}

ensure_frames_from_video () {
  local video="$1"; local dir="$2"
  if ! ls "$dir"/*.png 1>/dev/null 2>&1 && [[ -f "$video" ]]; then
    echo "[INFO] Extract frames from video: $video"
    ffmpeg -y -vsync 0 -i "$video" "$dir/%06d.png"
  fi
}

merge_frames () {
  local frames="$1" ; local out_mp4="$2" ; local fps="$3"
  if ! ls "$frames"/*.png 1>/dev/null 2>&1; then
    echo "[WARN] No frames under $frames, skip merge."
    return 0
  fi
  echo "[STEP] Merge frames → $out_mp4"
  ffmpeg -y -framerate "$fps" -i "$frames/%06d.png" \
         -c:v libx264 -pix_fmt yuv420p -movflags +faststart \
         "$out_mp4"
}

trim_frames_dir () {
  # dir 안의 %06d.png 시퀀스를 앞에서부터 max장만 남기고 뒷부분 삭제
  local dir="$1"; local max="$2"
  if ! ls "$dir"/*.png 1>/dev/null 2>&1; then return 0; fi
  local cnt
  cnt=$(ls "$dir"/*.png 2>/dev/null | wc -l | tr -d ' ')
  if [[ "$cnt" -gt "$max" ]]; then
    echo "[FIX] Trim $((cnt-max)) extra frames in $dir (keep first $max)"
    local i=$((max+1))
    while [[ $i -le $cnt ]]; do
      rm -f "$dir/$(printf '%06d.png' "$i")"
      i=$((i+1))
    done
  fi
}

run_one_model () {
  local model="$1"   # RSTT-S|RSTT-M|RSTT-L
  local out_dir="$2" # .../rstt_s|m|l

  local work="$RUN_DIR/_work_${model}"
  rm -rf "$work"
  mkdir -p "$work"
  ln -sf "$LR_MP4" "$work/lr.mp4"

  echo "[STEP] Run $model (workdir: $work)"
  ( cd "$work" && "$ROOT_DIR/upscale" "lr.mp4" --model "$model" )

  # 업스케일 결과 수거 (프레임/영상)
  local outdir=""
  if [[ -d "$work/lr.mp4.out" ]]; then
    outdir="$work/lr.mp4.out"
  else
    outdir="$(ls -d "$work"/.*.mp4.out "$work"/*.mp4.out 2>/dev/null | head -n1 || true)"
  fi

  local frames_src="" video_src=""
  if [[ -n "$outdir" && -d "$outdir" ]]; then
    if compgen -G "$outdir/*.png" > /dev/null; then
      frames_src="$outdir"
    elif compgen -G "$outdir/*.jpg" > /dev/null; then
      frames_src="$outdir"
    fi
    if compgen -G "$outdir/*.mp4" > /dev/null; then
      video_src="$(ls -t "$outdir"/*.mp4 | head -n1)"
    elif compgen -G "$work/*.mp4" > /dev/null; then
      video_src="$(ls -t "$work"/*.mp4 | head -n1)"
    fi
  fi

  if [[ -n "$frames_src" ]]; then
    echo "[INFO] Frames from: $frames_src"
    rsync -a --delete "$frames_src"/ "$out_dir/frames"/
  else
    echo "[WARN] No SR frame dir found for $model (will try video→frames fallback)"
  fi

  if [[ -n "$video_src" && -f "$video_src" ]]; then
    echo "[INFO] Video from: $video_src"
    cp -f "$video_src" "$out_dir/video/${RUN_ID}_${model}.mp4"
  fi

  normalize_frames_dir "$out_dir/frames"
  ensure_frames_from_video "$out_dir/video/${RUN_ID}_${model}.mp4" "$out_dir/frames"
  normalize_frames_dir "$out_dir/frames"
}

## ---------- 0) 입력 메타 ----------
echo "[INFO] Probing HR video..."
FPS=$(ffprobe -v 0 -of csv=p=0 -select_streams v:0 -show_entries stream=r_frame_rate "$HR_MP4" | awk -F/ '{printf("%.6f\n",$1/$2)}')
WIDTH=$(ffprobe -v 0 -of csv=p=0 -select_streams v:0 -show_entries stream=width "$HR_MP4")
HEIGHT=$(ffprobe -v 0 -of csv=p=0 -select_streams v:0 -show_entries stream=height "$HR_MP4")
echo "[INFO] HR: ${WIDTH}x${HEIGHT} @ ${FPS}fps"

## ---------- 1) HR → LR ----------
echo "[STEP] Downsample HR → LR (x${SCALE})"
ffmpeg -y -i "$HR_MP4" \
  -vf "scale=iw/${SCALE}:ih/${SCALE}:flags=bicubic" \
  -c:v libx264 -pix_fmt yuv420p -crf 18 -preset veryfast \
  -vsync 0 -fflags +genpts -start_at_zero -copyts \
  -an "$LR_MP4"

## ---------- 2) 프레임 추출 (GT, LR) ----------
echo "[STEP] Extract GT frames → $GT_FRAMES_DIR"
mkdir -p "$GT_FRAMES_DIR"
ffmpeg -y -vsync 0 -i "$HR_MP4" "$GT_FRAMES_DIR/%06d.png"

echo "[STEP] Extract LR frames → $LR_FRAMES_DIR"
mkdir -p "$LR_FRAMES_DIR"
ffmpeg -y -vsync 0 -i "$LR_MP4" "$LR_FRAMES_DIR/%06d.png"

## ---------- 3) RSTT 추론 (S/M/L) ----------
run_one_model "RSTT-S" "$OUT_S"
run_one_model "RSTT-M" "$OUT_M"
run_one_model "RSTT-L" "$OUT_L"

## ---------- 3.5) SR 프레임 개수 = GT 개수로 트림 ----------
GT_N=$(ls "$GT_FRAMES_DIR"/*.png 2>/dev/null | wc -l | tr -d ' ')
trim_frames_dir "$OUT_S/frames" "$GT_N"
trim_frames_dir "$OUT_M/frames" "$GT_N"
trim_frames_dir "$OUT_L/frames" "$GT_N"

## ---------- 4) SR 프레임 → 영상 병합 ----------
merge_frames "$OUT_S/frames" "$OUT_S/video/${RUN_ID}_RSTT-S.mp4" "$FPS"
merge_frames "$OUT_M/frames" "$OUT_M/video/${RUN_ID}_RSTT-M.mp4" "$FPS"
merge_frames "$OUT_L/frames" "$OUT_L/video/${RUN_ID}_RSTT-L.mp4" "$FPS"

## ---------- 5) 평가 (eval_vsr.py는 그대로) ----------
echo "[STEP] Evaluate full sequence (PSNR/SSIM/MS-SSIM/LPIPS)"
python3 "$ROOT_DIR/eval/eval_vsr.py" --gt "$GT_FRAMES_DIR" --sr "$OUT_S/frames" --out "$ROOT_DIR/eval/reports/${RUN_ID}_RSTT-S.txt" --both --shave 4
python3 "$ROOT_DIR/eval/eval_vsr.py" --gt "$GT_FRAMES_DIR" --sr "$OUT_M/frames" --out "$ROOT_DIR/eval/reports/${RUN_ID}_RSTT-M.txt" --both --shave 4
python3 "$ROOT_DIR/eval/eval_vsr.py" --gt "$GT_FRAMES_DIR" --sr "$OUT_L/frames" --out "$ROOT_DIR/eval/reports/${RUN_ID}_RSTT-L.txt" --both --shave 4

echo "[DONE] All outputs saved under: $RUN_DIR"
