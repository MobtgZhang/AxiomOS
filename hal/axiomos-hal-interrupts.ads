with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.HAL.Interrupts is
   procedure Initialize_Shootdown (CPU, Hardware_Id : U64; Result : out Status);
   function Send_Shootdown (CPU, Hardware_Id : U64) return Boolean;
   function Send_Reschedule (CPU, Hardware_Id : U64) return Boolean renames Send_Shootdown;
   function Block_Supported return Boolean;
   function Block_Uses_Line return Boolean;
   procedure Block_Connect_Line (Config, Hardware_Id : U64; Result : out Status);
   function Block_Controller_Address return U64;
   function Block_Is_Destination return Boolean;
   procedure Block_Message (Address : out U64; Data : out U32);
   procedure Block_Acknowledge;
   procedure Block_Wait_Window;
   procedure Wait_For_Interrupt
     with Import, Convention => C, External_Name => "axiom_idle_irq";
end AxiomOS.HAL.Interrupts;
