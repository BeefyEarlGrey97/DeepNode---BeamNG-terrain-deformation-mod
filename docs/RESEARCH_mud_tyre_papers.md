# Mud-tyre papers (2026-12-02)

Read for grounded mud physics (user's folder of 13 PDFs, 12 distinct; `288350897.pdf` is the
Tsitouridis thesis again). What each gave DeepNode, and what was used.

| Paper | Used for |
|---|---|
| Tsitouridis, *Terramechanics and Soil-Wheel Interactions for Road Vehicle Applications*, PhD Loughborough 2019 | Bulldozing as part of rolling resistance (2.2.2.2); rear contact ~0.2 R from elastic recovery (ch. 3) -> rebound 0.02 R (`stamp.relaxKeep` 0.94); bulldozing pile zT = 1000 R B z (sand, rigid rig wheels; not used: extrapolates badly to pneumatic truck tyres) |
| Battiato, *Soil-tyre interaction analysis for agricultural tractors*, PhD Padova | Bekker compaction + bulldozing resistance (Bekker 1956/1960); measured clay soil: c 24.4 kPa, phi 18 deg, K 0.014 m, Kc / Kphi before and after the front wheel (multi-pass) -> mud c / phi scale |
| Arai et al., J. Terramechanics 125 (2027) | Bulldozing on the wheel side under slip (Rb from earth pressure x sinkage) and terrain-deformation actions (moving, compressive, rolling) |
| Ishigami, Kewlani, Iagnemma, ICRA 2010 | Wheel force model with side bulldozing Rb(h) as a function of sinkage |
| Hao Li, *Off-road tire-soil interaction*, PhD Kaiserslautern | Wong repetitive loading p = (kc/b + kphi) zA^n - ku (zA - z) (unloading); bulldozing term in the lateral force fit; Wong sandy loam table |
| Pavlov & Johnson, ICRA 2019 | Soil displacement when a wheel trenches (spin dig already in the mod) |
| Schreiber & Kutzbach 2008 | Drawbar pull / slip / rolling resistance criteria for soft soil |
| Nakashima 2008 (FE-DEM), Yamashita 2018 (FE tyre-soil), Homma 2026 (grid data-driven), Melzi 2014, Kita 2024, Jasoliya 2024 | Background, read by title / abstract only (numerical tyre-soil models, ride comfort, obstacle climbing); no closed form the mod can run per frame |

Formulas in the mod:
- Bulldozing per m of face (Bekker / Wong): Rb/b = 0.67 c z Kc + 0.5 gamma z^2 Kgamma,
  Kc = (Nc - tan phi) cos^2 phi, Kgamma = (2 Ngamma / tan phi + 1) cos^2 phi; Vesic
  Nq = e^(pi tan phi) tan^2(45 + phi/2), Nc = (Nq - 1) cot phi, Ngamma = 2 (Nq + 1) tan phi.
  `main.lua P.plowPerWidth`.
- Bearing sinkage (already in, 2026-11-08): z = (3 W / ((3 - n)(kc + b kphi) sqrt(D)))^(2/(2n+1)).
- Mud cake mass: density x cake volume (`wheelMud mudKg`).

Not used (no data that fits): unloading stiffness ku values (none in these papers), slip sinkage
coefficients (the papers show trends, not a law for tyres in clay), bulldozing pile height for
pneumatic tyres.

The video the user linked (YouTube XLm9-NSg8NY) was not watched (no yt-dlp; user chose to skip);
the earlier Ural bog video study (memory deepnode-ural-bog-video-study) stood in.
