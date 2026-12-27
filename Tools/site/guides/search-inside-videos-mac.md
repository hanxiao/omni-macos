title: Search inside videos and recordings on a Mac by what happens
h1: Find a moment in a video
description: How to find a scene in a video or a sentence in a voice recording on a Mac by describing it, without uploading the file and without a transcript.
short: Scenes in videos and things said in recordings, at their time.
date: 2026-12-26

A folder of clips called MVI_0193 to MVI_0412, and you need the one where the rocket lifts off. Omni looks at the frames of a video and listens to its sound, so you can describe what you see or what is said.

![rocket](“rocket lifting off” finds NASA’s film of the Apollo 11 launch. The film is opened with the space bar.)

## What macOS does

For videos in your Photos library, Photos finds a key moment from a description when Apple Intelligence is on, and since macOS 27.3 Siri AI [finds videos by describing them](https://support.apple.com/en-us/127257). For recordings made in Voice Memos, the app [searches the titles and the transcripts](https://support.apple.com/guide/voice-memos/view-a-transcription-of-a-recording-vm4a03609f0d/mac).

Clips in a folder, a drive full of footage or a recording from another app are in neither.

## With Omni {steps}

1. Install it with `brew install omni` and add the folder the videos and recordings are in.
2. Describe the scene or what was said: “rocket lifting off”, “what time is the ferry”. Ask the way you would ask a person.
3. Add `type:video` or `type:audio` to see only those.
4. Read the Match column. “Frame at 4:00” is a scene, “Speech at 2:00” is something said, and the time is where that part begins.
5. Press the space bar to look, or Return to open it. A long recording opens in QuickTime Player at the part that matched.

![ferry](The time of the ferry is only said out loud, in a voice memo called “Voice memo 14”.)

It reads MP4, MOV, M4V, MKV, WebM, AVI and MPEG video, and MP3, M4A, WAV, AAC, FLAC, OGG, AIFF and CAF sound.

## What it gets wrong

- The time is a part of the film, not a frame. Pictures are matched four minutes at a time and speech one minute at a time. A shorter clip is one piece, and says only “Video”.
- By default it looks at 32 frames in each four minutes, one every seven or eight seconds. Something that is on screen for two seconds can fall between them.
- It matches the meaning of speech and keeps no transcript, so it is not the tool for an exact quotation. On our nine spoken questions the right recording came first for six, and for seven with the larger model, Small.
- Video takes longer to index than photos: every clip has to be decoded.
