# Comparison with September 2026

Written by `SeptemberComparisonTests`; do not edit. September means the rules of commit `6d7b73cd`, in
force on 14 September 2026 and kept in `MovesTests/SeptemberReference.swift`. All days are invented.

## Trips

A trip is right when its mode matches and it starts and ends within 10 minutes of the real one.

| Day | What happened | September | Now |
| --- | --- | --- | --- |
| Drive to work and back | 2 trips | 2 right | 2 right |
| The same without visits from iOS | 2 trips | 0 right, 2 missed | 2 right |
| The same with one visit missing | 2 trips | 0 right, 1 wrong, 2 missed | 2 right |
| Departure not reported | 1 trip | 1 right | 1 right |
| Visits but no fixes on the way | 1 trip | 1 right | 1 right |
| Walk to the car, then drive | 2 trips | 1 right, 1 missed | 2 right |
| The same with a fix at the car | 2 trips | 1 right, 1 missed | 2 right |
| Drive with a three minute stop | 1 trip | 1 right | 1 right |
| Drive with a 20 minute stop iOS did not report | 2 trips | 0 right, 1 wrong, 2 missed | 2 right |
| Motorway drive | 1 trip | 0 right, 1 wrong, 1 missed | 1 right |
| Train ride, tracks not checked | 1 trip | 1 right | 0 right, 1 wrong, 1 missed |
| Walk from home and back | 1 trip | 1 right | 1 right |
| Walk that only motion noticed | 1 trip | 0 right, 1 missed | 1 right |
| Drive without motion history | 1 trip | 1 right | 1 right |
| Flight | 1 trip | 1 right | 1 right |

## Routes

Trips on an invented street grid. *Off by* is the farthest that any part of the way taken lies from the drawn line.

| Trip | Points | Way taken | September | Now |
| --- | --- | --- | --- | --- |
| Walk with one corner, only start and end | 2 | 1101 m | 1101 m, off by 499 m | 1101 m, off by 499 m |
| Round walk, a point every 250 m | 20 | 4604 m | 4404 m, off by 299 m | 4604 m, off by 100 m |
| Round walk, a point every 700 m | 8 | 4604 m | 3401 m, off by 299 m | 4604 m, off by 299 m |
| Round walk, map refuses the fourth request | 20 | 4604 m | 4061 m, off by 83 m | 4490 m, off by 100 m |
| Bicycle ride with a detour, a point every 450 m | 13 | 5005 m | 5005 m, off by 100 m | 5005 m, off by 0 m |
| Drive across town, a point every 500 m | 21 | 9606 m | 9606 m, off by 399 m | 9606 m, off by 199 m |
| Drive across town, map refuses the fourth request | 21 | 9606 m | 7421 m, off by 166 m | 9012 m, off by 199 m |

## Days in detail

Times are hours and minutes since the start of the day's recording.

### Drive to work and back

```
What happened
  1:00–1:25 automotive
  9:25–9:50 automotive
September
  1:00–1:25 automotive, 15.0 km
  9:25–9:50 automotive, 15.0 km
Now
  1:00–1:25 automotive, 15.0 km
  9:25–9:50 automotive, 15.0 km
```

### The same without visits from iOS

```
What happened
  1:00–1:25 automotive
  9:25–9:50 automotive
September
  no trips
Now
  1:00–1:26 automotive, 15.0 km
  9:25–9:51 automotive, 15.0 km
```

### The same with one visit missing

```
What happened
  1:00–1:25 automotive
  9:25–9:50 automotive
September
  1:00–9:50 cycling, 30.1 km
Now
  1:00–1:26 automotive, 15.0 km
  9:25–9:50 automotive, 15.0 km
```

### Departure not reported

```
What happened
  1:00–1:20 cycling
September
  1:03–1:20 cycling, 5.0 km
Now
  1:00–1:20 cycling, 5.0 km
```

### Visits but no fixes on the way

```
What happened
  1:00–1:20 cycling
September
  1:00–1:20 cycling, 5.0 km
Now
  1:00–1:20 cycling, 5.0 km
```

### Walk to the car, then drive

```
What happened
  1:00–1:10 walking
  1:10–1:35 automotive
September
  1:00–1:35 automotive, 20.8 km
Now
  1:00–1:08 walking, 0.6 km
  1:08–1:35 automotive, 20.2 km
```

### The same with a fix at the car

```
What happened
  1:00–1:10 walking
  1:10–1:35 automotive
September
  1:00–1:35 automotive, 20.8 km
Now
  1:00–1:10 walking, 0.8 km
  1:10–1:35 automotive, 20.0 km
```

### Drive with a three minute stop

```
What happened
  1:00–1:30 automotive
September
  1:00–1:30 automotive, 18.0 km
Now
  1:00–1:30 automotive, 18.0 km
```

### Drive with a 20 minute stop iOS did not report

```
What happened
  1:00–1:12 automotive
  1:32–1:47 automotive
September
  1:00–1:47 automotive, 18.0 km
Now
  1:00–1:13 automotive, 8.0 km
  1:32–1:47 automotive, 10.0 km
```

### Motorway drive

```
What happened
  1:00–1:45 automotive
September
  1:00–1:45 train, 80.2 km
Now
  1:00–1:45 automotive, 80.2 km
```

### Train ride, tracks not checked

```
What happened
  1:00–1:45 train
September
  1:00–1:45 train, 80.2 km
Now
  1:00–1:45 automotive, 80.2 km
```

### Walk from home and back

```
What happened
  1:00–1:40 walking
September
  1:00–1:40 walking, 2.4 km
Now
  1:00–1:40 walking, 2.4 km
```

### Walk that only motion noticed

```
What happened
  1:00–1:16 walking
September
  no trips
Now
  1:00–1:16 walking
```

### Drive without motion history

```
What happened
  1:00–1:25 automotive
September
  1:00–1:25 automotive, 15.0 km
Now
  1:00–1:25 automotive, 15.0 km
```

### Flight

```
What happened
  1:00–3:10 plane
September
  1:00–3:10 plane, 1398.3 km
Now
  1:00–3:10 plane, 1398.3 km
```
