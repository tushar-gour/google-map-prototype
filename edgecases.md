edge cases:

1. user is still - will cause heavy gps error upto 300m causing it to show user in another street or smth

   > good internet and gps connection, better gps hardware

2. user is in metro - will capture raw data points and show scattering of locations. snap to road will snap the path to nearest road and it wont matter how far the nearest road is

   > allow user to mark him onboarding and dropping of the metro and use the track path to mark the location

3. user is walking near tall buildings - gps signals bounce off buildings and give 10-50m wrong readings causing the path to zigzag or jump to nearby streets

   > kalman filter and motion filter reduce most of this but some error will remain because phone gps is not accurate enough in such areas

4. user crosses the road in the middle not at intersection - snap to road will route the path all the way to the nearest intersection and back instead of showing a straight line across

   > crossing detection checks if the user walked a short straight line perpendicular to the road and keeps the straight path instead of snapping to intersection

5. user is walking on the sidewalk - gps shows them 2-5m from road center but snap to road pulls them to the middle of the road

   > sidewalk detection can work only when the offset is consistently more than 8m. for normal sidewalks 2-3m from road phone gps cannot tell the difference because gps error itself is 3-20m

6. user enters or exits a building - gps loses signal inside and gives very wrong readings. when they come out the first gps fix can be 20-50m off from actual position

   > detect accuracy drop and speed drop to mark building entry. warm up phase after exit rejects bad readings until gps settles. exact position at building door is not possible with phone gps

7. user is in a tunnel or underpass - gps signal is completely lost. phone either gives last known location or jumps randomly

   > detect gps signal loss and pause tracking. connect the last point before tunnel to first good point after tunnel with a straight line or snap to known road

8. user is on a flyover and another user is on the road below - both show same lat lng because phone gps altitude accuracy is plus minus 20-50m

   > not possible to solve with phone gps alone. would need barometer data and even that is not reliable enough

9. first few seconds after starting tracking - gps has not locked properly and gives readings 50-100m off

   > warm up phase waits for gps accuracy to improve before accepting points. reject readings with accuracy worse than 30m

10. user is in auto or bus on a narrow street - path keeps jumping between parallel streets because gps error is larger than the distance between streets

    > snap to road with directions api picks the most logical road but if streets are very close like 10-15m apart gps cannot reliably tell which one

11. user takes a sharp turn at a corner - path cuts through the building at the corner instead of following the road

    > turn aware smoothing detects sharp bearing changes and preserves the turn shape instead of smoothing it out

12. user walks through a park or open ground with no roads - snap to road pulls the entire path to the nearest road even though user was never on a road

    > off road detection compares filtered path to snapped path. if they are too far apart it keeps the filtered gps path instead of the snapped one

13. phone is in pocket or bag - gps readings are slightly worse because body blocks some satellite signals adding 2-5m extra error

    > no fix needed. the filtering pipeline handles this level of error normally

14. user switches from walking to auto mid trip - the min distance and speed filters tuned for walking will reject fast auto readings as spikes

    > transport mode detection uses a rolling window of speed readings to switch between walking cycling and vehicle modes and adjusts filter settings accordingly

15. budget phones with weak gps hardware - phones like low end xiaomi realme oppo give consistently worse gps with 15-30m error even in open sky

    > use google fused location provider instead of raw location manager. fused provider uses wifi and cell towers along with gps to improve accuracy on weak hardware

16. user stops at a location for 10-30 mins
    > allow user to mark they are stopped and do not show path until he marks he is not stopped again.
