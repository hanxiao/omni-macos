#!/bin/zsh
# The site's copy of a film: 1080p30 H.264 with the paper's grain smoothed, which costs more bits than the picture does.
# usage: web.sh <master.mp4> <out.mp4>
ffmpeg -v error -y -i $1 -vf "scale=1920:1080:flags=lanczos,hqdn3d=3:2:5:5,fps=30" -c:v libx264 -preset slow -crf 29 -profile:v high -pix_fmt yuv420p -threads 6 -c:a aac -b:a 128k -movflags +faststart $2
