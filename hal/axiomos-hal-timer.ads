with AxiomOS.Boot.Protocol;
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.HAL.Timer is
   procedure Initialize (Info : Boot.Protocol.Boot_Info; Result : out Status; Bootstrap : Boolean := True);
   procedure Arm;
   procedure Stop;
   procedure Acknowledge;
end AxiomOS.HAL.Timer;
