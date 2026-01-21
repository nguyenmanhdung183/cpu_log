for i in {20..1}; do
  from=$(date -d "2026-01-21 21:25:09 -${i} min" +"%Hh%Mm%Ss")
  to=$(date -d "2026-01-21 21:26:28 -${i} min" +"%Hh%Mm%Ss")
  touch "cpu_log_rrc_2026.01.21_from_${from}_to_${to}"
done
