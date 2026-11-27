#!/bin/sh
# Lambda handler: the Web Adapter layer (AWS_LAMBDA_EXEC_WRAPPER=/opt/bootstrap) runs this,
# waits for /actuator/health, then forwards each request to the app on port 8080.
exec java -XX:MaxRAMPercentage=60 -XX:+UseSerialGC -Xss512k -XX:+ExitOnOutOfMemoryError \
  -jar /var/task/app.jar
