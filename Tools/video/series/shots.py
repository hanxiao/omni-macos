# The paper world's shots: a still (the first frame, and for a cover the film's thumbnail), then the still brought to life.
# usage: shots.py still|move [name ...]     (no names: everything missing)
import os, sys, subprocess
from concurrent.futures import ThreadPoolExecutor
import gem
sys.path.insert(0, os.path.join(gem.HERE, "..", "launch"))
import gen

OUT = os.path.join(gem.WORK, "shots"); L = os.path.join(gem.HERE, "..", "work", "launch")
MOLE = os.path.join(L, "style", "b-mole.png")
WORLD = os.path.join(L, "assets", "bg-strata.png")

def style(accent, mole=True):
    s = ("Handcrafted cut-paper diorama photographed in a studio with a macro lens. Layered matte cardstock with visible cut "
            "edges, paper fibre texture, real depth between the layers, soft contact shadows, soft warm key light from the upper left, "
            "shallow depth of field. Restrained palette: cream #F3EDE2, kraft #C9A27A, soil browns #6B4A33 and #3A2A20, ink #1D1D1F, "
            f"soft teal #7FD8D0, and one accent, {accent}. Calm, precise, editorial, generous empty space. The mole is exactly the "
            "character of the first reference image: same cut-paper fur, face, eyes, nose, buck teeth and proportions, no clothes. The second "
            "reference image shows the material and light of the world. No text, no letters, no numbers, no logos, no user interface, no people.")
    return s if mole else s.split("The mole is exactly")[0] + "No animals, no characters, no text, no letters, no numbers, no logos, no people."

LOCK = ("Handcrafted stop-motion animation of exactly this paper diorama, animated on twos. Everything keeps its paper look, its place and "
        "its light. No new objects, no text, no letters. ")

# name: (accent, still, seconds, movement, extra reference shots)
S = {
 # The moon sequence of the reel that film 02 searches.
 "02-moon1": ("coral", "A wide night scene on the moon, all cut paper: a grey layered paper moonscape with craters, a small coral and cream paper rocket with three legs standing on it, black paper sky with small paper stars, a round paper Earth in ocean blue and green low in the sky.", 8, "The little paper rocket comes down slowly from the top of the picture on a flickering paper flame, lands on its three legs and settles, and grey paper dust hops up in small steps. The camera is locked off.", []),
 "02-moon2": ("coral", "On the grey paper moon, medium shot: the coral and cream paper rocket at the left with its round hatch open and a paper ladder down to the ground; the mole in a white paper spacesuit, its helmet a clear round bowl so the whole face is seen, is halfway down the ladder, back turned a little, looking down at the ground. Black paper sky, paper stars, a paper Earth at the right.", 8, "The mole in the spacesuit climbs down the ladder rung by rung in stop motion and sets both feet carefully on the moon, then looks up amazed. The camera follows it down a little.", ["02-moon1"]),
 "02-moon3": ("coral", "On the grey paper moon, wide shot from the side: the mole in the white paper spacesuit with the clear round helmet in the middle of a slow high hop between two craters, all four paws out, the coral paper rocket small behind it, black paper sky with stars and a paper Earth.", 8, "The mole hops across the moon in slow high jumps from left to right, landing in little puffs of paper dust, joyful. The camera follows it slowly.", ["02-moon2"]),
 "02-moon4": ("coral", "On the grey paper moon, medium shot: the mole in the white paper spacesuit with the clear round helmet has just put a plain coral paper flag on a stick into the ground, with nothing written or drawn on the flag, and stands beside it proudly. Black paper sky, paper stars, a paper Earth above.", 8, "The mole pushes the flag into the ground, the plain paper flag unfolds, and the mole salutes. The camera moves slowly closer.", ["02-moon2"]),
 "02-moon5": ("coral", "On the grey paper moon, seen from behind: the mole in the white paper spacesuit with the clear round helmet sits on the rim of a crater and looks at a big round paper Earth in ocean blue, green and cream rising over the horizon, paper stars all over the black sky.", 8, "The big paper Earth rises slowly behind the horizon, the stars twinkle in steps, and the mole waves at it. The camera moves slowly back.", ["02-moon2"]),

 "01-cover": ("soft teal", "A tall cross-section of the ground. On top, near the right, a small paper desk with an open paper laptop under a pale cream sky. "
   "Below it, filling the frame, thick layers of paper soil packed with things: instant photos, folded letters, film strips, a cassette tape, "
   "sheets of paper, a folder. In the lower right third a round burrow glowing teal, the mole inside, looking up at the viewer, delighted, holding up one instant photo. "
   "A tunnel winds from the desk down to the burrow. The left half of the frame is calm, plain layered paper soil in dark browns with almost nothing in it.", 6,
   "The mole raises the photo a little higher and tilts its head, blinking. A few paper crumbs trickle down the tunnel. The camera makes a slow, small push in toward the burrow.", []),
 "01-dive": ("soft teal", "Looking straight down a round tunnel dug through many layers of paper soil, like looking into a well, layers of kraft, tan, brown and deep brown receding "
   "into the depth, with instant photos, film strips, letters, a cassette tape and folders sticking out of the walls, and a small glowing teal light far away at the very end.", 5,
   "The camera flies fast and smoothly down through the tunnel, layer after layer passing close by the lens, photos, film strips and letters rushing past, toward the teal light, which grows until it fills the frame.", []),
 "01-space": ("soft teal", "A vast dark cavern of deep brown paper, lit teal from below. Dozens of paper things float in the air in a loose cloud, hanging on nothing: instant photos with simple paper landscapes, "
   "sheets of paper, short film strips, cassette tapes, small folders. The mole, small, stands at the bottom centre and looks up in wonder.", 7,
   "The floating things slowly drift and turn, then glide together into a few tight groups, each group mixing photos, sheets, film strips and cassettes. The mole turns its head to follow. The camera rises very slowly.", []),
 "02-cover": ("coral red #E4674E", "A cosy underground cinema in a burrow. On the right the mole stands beside a paper film projector with two big reels, one paw on the crank. The projector throws a soft cone of light to the left onto "
   "a large blank cream paper screen framed by coral red paper curtains. Two rows of tiny empty paper seats. The screen is large, flat, straight on and completely empty.", 6,
   "The reels turn steadily, the mole cranks and looks toward the screen, dust-like paper specks drift in the cone of light, the light flickers slightly. The screen stays blank. The camera is locked off.", []),
 "02-cut": ("coral red #E4674E", "Top three-quarter view of a wide paper cutting table. A long blank film strip of dark paper with sprocket holes and empty cream frames runs across the whole table from left to right. The mole stands behind the table holding paper scissors with coral handles, about to cut the strip.", 6,
   "The mole cuts the film strip with the scissors, once, twice, three times, and the pieces slide apart with small even gaps between them. The camera is locked off.", []),
 "02-ear": ("coral red #E4674E", "Close shot in a warm burrow: the mole sits next to a paper gramophone with a large coral red horn and leans in with one paw behind its ear, listening with closed eyes. Out of the horn come wavy ribbons of cream and teal paper, floating to the left across a dark empty background.", 5,
   "The paper ribbons ripple like sound waves flowing out of the horn to the left. The mole nods gently to the rhythm. The gramophone disc turns. The camera is locked off.", []),
 "03-cover": ("golden yellow #E9B44C", "A monumental wall in a dark paper cavern, built of thousands of small identical paper tiles in a perfect grid, each tile either golden yellow or dark brown, like a huge punched card. The mole, small, stands at the bottom right with a paper flashlight and lights up a round patch of the wall. "
   "The left half of the wall lies in calm shadow.", 6,
   "The mole sweeps the flashlight's round patch of light slowly along the wall from right to left; tiles glint where the light passes. The mole follows with its head. The camera is locked off.", []),
 "03-web": ("golden yellow #E9B44C", "The mole sits in the middle of a big tangled web of golden yellow yarn strung between dozens of paper cards pinned all over a dark brown wall. The yarn is wrapped around the mole's belly and one ear. It holds one loose end in its paw and looks at it, puzzled.", 6,
   "Two of the paper cards drop off the wall, their threads go slack, and the mole hurriedly pulls and re-ties the threads, getting more tangled, then looks at the viewer with a sigh. The camera is locked off.", []),
 "04-cover": ("leaf green #8DB36B", "A tidy paper workbench seen from the front. Along the whole bench lies one long horizontal strip made of many cream and kraft paper pieces, joined edge to edge like a train. One single gap in the strip. The mole stands behind the bench at the right and holds one bright green paper piece above the gap, "
   "concentrating. The mole's nose is dark brown as in the reference. Above the bench the wall is empty warm cream paper.", 6,
   "The mole lowers the green paper piece into the gap, it clicks into place and the strip is complete, then the mole pats it and looks up, pleased. Nothing else moves. The camera is locked off.", []),
 "04-yield": ("leaf green #8DB36B", "An underground paper tunnel crossing, side view. The mole stands at the left with a wooden paper cart loaded with kraft paper bricks and holds up one paw, waiting. A narrow vertical shaft crosses the tunnel in the middle, open and empty, lit in teal from above.", 5,
   "A small teal paper plane swoops down the shaft, loops and flies back up. The mole waits politely and follows it with its eyes, then leans into the cart and starts pushing it to the right through the crossing. The camera is locked off.", []),
 "05-cover": ("ink blue #3F6C9E", "A small paper print shop in a burrow. On the right the mole sits at an old paper typewriter, both paws on the keys; a clean cream sheet rises out of it, blank. On the left, on an easel, a large crumpled, stained, slightly tilted old page with grey blurred illegible lines that are only rough grey bars. An ink blue paper lamp hangs above.", 6,
   "The mole types quickly with both paws, glancing left at the old page and back; the clean sheet rises out of the typewriter in small steps with every line; the lamp sways slightly. The camera is locked off.", []),
 "05-guess": ("ink blue #3F6C9E", "A paper workbench. At the left a tiny baby mole, same design but one third the size, has just laid three small blank ink blue paper tiles in a row. At the right the big mole bends over the tiles with a round paper magnifying glass. Plain warm wall behind.", 6,
   "The tiny mole proudly pushes the third tile into line. The big mole moves the magnifying glass over the three tiles one after another, nods at the first two, flicks the third one away with a claw and puts down a new cream tile in its place. The camera is locked off.", []),
 "06-cover": ("moss green #7C9A5E", "A large relief map made of stacked paper contour layers on a table, seen from a three-quarter angle: several islands of cream, kraft and moss green paper in a sea of soft teal paper, with small paper photos standing on the islands like signposts. The mole leans over the far right edge of the map with a round paper magnifying glass, curious. "
   "The upper left of the frame is empty, softly blurred warm paper.", 6,
   "The mole moves the magnifying glass slowly over an island and leans closer; the little photos on the islands wobble. The camera drifts very slowly over the map to the left.", []),
 "06-rise": ("moss green #7C9A5E", "Top view of a flat sea of soft teal paper scattered with hundreds of tiny square paper photos and tiny sheets, spread evenly and at random. Nothing else.", 6,
   "The tiny photos and sheets slide across the teal paper and gather into six separate clusters, and under each cluster an island rises out of the sea as stacked contour layers of cream, kraft and moss green paper. The camera is locked off.", []),
 "07-cover": ("indigo #5B5FA6", "A night study in a burrow. Through a round window an indigo paper night sky with a cream moon. An endless ribbon of small blank cream paper pictures runs across the whole frame from left to right like a film, wound at the right on a big wooden paper wheel with a crank. The mole stands at the wheel with both paws on the crank, turning it back. "
   "Upper left: plain dark indigo-brown wall.", 6,
   "The mole turns the crank and the ribbon of pictures runs smoothly from left to right onto the wheel. Stars twinkle in the window. The camera is locked off.", []),
 "07-curtain": ("indigo #5B5FA6", "Straight-on view of a paper shelf with a row of blank cream picture cards at night. The mole stands at the right and holds the cord of an indigo paper curtain that hangs open at the side.", 5,
   "The mole pulls the cord and the indigo curtain slides across the shelf until everything behind it is covered, then the mole gives a small satisfied nod. The camera is locked off.", []),
 "08-cover": ("lilac #A58BD0", "An underground library made of paper. Behind a wooden paper counter on the right stands the mole as the librarian, in front of tall shelves packed with folders, rolled papers, photos, film reels and cassettes. At the left in front of the counter a small friendly paper robot with a round lilac paper head, two dot eyes and an antenna leans on the counter and raises one hand, asking. "
   "Above the robot the wall is dark and empty.", 6,
   "The robot tilts its head and gestures with one hand as if asking. The mole listens, nods, turns to the shelves behind it and reaches for a folder. The robot's antenna wobbles. The camera is locked off.", []),
 "08-hand": ("lilac #A58BD0", "The same lilac robot and the same mole as in the third reference image, now in a close shot across the paper library counter: the mole at the right holds out one single cream sheet with a small teal bookmark ribbon to a small paper robot with a round lilac paper head and dot eyes at the left. Beside the mole on the counter stands a thick tall stack of paper. Shelves blurred in the background.", 5,
   "The mole hands the single sheet over the counter. The robot takes it with both hands, reads it moving its head from left to right, and its antenna perks up. The thick stack stays where it is. The camera is locked off.", ["08-cover"]),
 "09-cover": ("sky blue #6FA8DC", "A wide paper landscape at dusk with a big sky blue paper sky. Two hills, far apart, one at the left and one at the right, each with a tiny paper house with a lit window on top. In the cross-section of the ground under each house a round burrow glowing teal with a mole in it, the two moles looking toward each other. Between them only dark paper soil. The sky in the upper middle is large and empty.", 6,
   "The two moles wave to each other. Then both start digging toward each other, and a thin tunnel lit in teal opens from each burrow toward the middle. Small clouds drift. The camera is locked off.", []),
 "09-relay": ("sky blue #6FA8DC", "Underground cross-section with three round burrows glowing teal in a row, joined by two tunnels. The mole in the left burrow has just handed a small closed sky blue paper tube with a wax seal to the mole in the middle burrow, who carries it on its shoulder. The mole in the right burrow waits with open paws.", 6,
   "The mole in the middle carries the sealed blue tube on its shoulder through the right tunnel to the right burrow and hands it to the waiting mole, who hugs it. The tube stays closed. The camera is locked off.", []),
 "09-sleep": ("sky blue #6FA8DC", "Close shot of the mole asleep in a round burrow at night, curled up under a small sky blue paper blanket, eyes closed, a dim warm light.", 5,
   "The sleeping mole breathes slowly, the blanket rises and falls, one ear twitches. The camera is locked off.", []),
 "10-cover": ("hot orange #EE7B30", "Split scene in a dark paper cavern. On the left a huge paper furnace with a wide open door full of big layered hot orange and yellow paper flames, filling the left half. On the right, on a small wooden paper stool, a tiny neat paper lantern box with a calm teal light. The mole stands in the middle between them, one paw on a tall paper lever, looking at the viewer.", 6,
   "The paper flames flicker wildly in layers. The mole looks at the furnace, then at the little lantern, then at the viewer and raises its eyebrows. The camera is locked off.", []),
 "10-switch": ("hot orange #EE7B30", "The same cavern: a huge paper furnace with big hot orange paper flames on the left, a small teal paper lantern box on a stool on the right, the mole in the middle with both paws on a tall paper lever that points left.", 5,
   "The mole pulls the lever hard over to the right. The orange flames in the furnace shrink and go out, the furnace door falls shut and goes dark, and the small lantern lights up and fills the whole cavern with calm teal light. The mole dusts off its paws. The camera is locked off.", ["10-cover"]),
 "10-slots": ("hot orange #EE7B30", "A large flat paper machine front, straight on, with a row of eight horizontal slots of different, increasing lengths, each slot glowing teal inside. At the left the mole holds a long strip of kraft paper of medium length and looks from the strip to the slots.", 6,
   "The mole compares the strip with the slots, slides it into the slot of exactly the right length, and that slot lights up brighter. Then it picks up a shorter strip and slides it into a shorter slot. The camera is locked off.", []),
}

def still(name):
    acc, desc, secs, move, extra = S[name]; p = os.path.join(OUT, name + ".png")
    if not os.path.exists(p):
        bare = name in ("01-dive", "06-rise")
        refs = ([WORLD] if bare else [MOLE, WORLD]) + [os.path.join(OUT, e + ".png") for e in extra]
        data = gen.generate(f"{desc}\n\nStyle: {style(acc, not bare)}", refs, "16:9", "4K", "gemini-3-pro-image")
        open(p, "wb").write(data)
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", p, "-vf", "scale=1920:1080", "-q:v", "2", p[:-4] + ".jpg"], check=True)
    return name

def move(name, res="1080p"):
    acc, desc, secs, mv, extra = S[name]; p = os.path.join(OUT, name + ".mp4")
    if not os.path.exists(p):
        gem.video(p, LOCK + "The video starts on exactly this image. " + mv, [os.path.join(OUT, name + ".jpg")], secs, res)
    return name

if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    kind, names = sys.argv[1], sys.argv[2:] or list(S)
    with ThreadPoolExecutor(5) as ex:
        futs = {n: ex.submit(still if kind == "still" else move, n) for n in names}
        for n, f in futs.items():
            try: print("done", f.result(), flush=True)
            except Exception as e: print("FAILED", n, str(e)[:200], flush=True)
