C Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
C SPDX-License-Identifier: MIT-0
C
C Minimal FLUKA 4.x user routine used to show the compile and link step of the container.
C It is called once at initialization when the input contains a USRICALL card, and prints
C one line to the FLUKA output file. It is original sample code, not taken from FLUKA.
      SUBROUTINE USRINI ( WHAT, SDUM )
      INCLUDE 'dblprc.inc'
      INCLUDE 'dimpar.inc'
      INCLUDE 'iounit.inc'
      DIMENSION WHAT (6)
      CHARACTER SDUM*8
      WRITE ( LUNOUT, * ) ' USRINI (sample user routine) called,',
     &                    ' SDUM = ', SDUM
      RETURN
      END
