with AxiomOS.HAL.CPU;
package body AxiomOS.HAL.Interrupts is
   use type U32, U64;
   MSI_Doorbell : constant U64 := 16#2FF0_0000#;
   Vector : constant U32 := 32;
   Enable : constant U32 := 16#1604#;
   Pending : constant U32 := 16#1804#;
   IP_Map : constant U32 := 16#14C0#;
   Core_Map : constant U32 := 16#1C20#;
   Destination : U64;
   function Core_ID return U64
     with Import, Convention => C, External_Name => "axiom_bootstrap_id";
   function Read_IOCSR (Register : U32) return U32
     with Import, Convention => C, External_Name => "axiom_iocsr_read32";
   procedure Write_IOCSR (Register, Value : U32)
     with Import, Convention => C, External_Name => "axiom_iocsr_write32";
   procedure Enable_Extioi
     with Import, Convention => C, External_Name => "axiom_enable_extioi";
   function Block_Handler return U64
     with Import, Convention => C, External_Name => "axiom_pci_queue_irq";
   procedure Wait_Window
     with Import, Convention => C, External_Name => "axiom_block_wait_window";
   procedure Enable_IPI
     with Import, Convention => C, External_Name => "axiom_enable_ipi";
   procedure Initialize_Shootdown (CPU, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (CPU);
   begin
      Result := Unsupported;
      if Hardware_Id > 1023 or else Hardware_Id /= Core_ID then return; end if;
      Write_IOCSR (16#100C#, 2);
      Write_IOCSR (16#1004#, 2);
      Enable_IPI;
      Result := Success;
   end Initialize_Shootdown;
   function Send_Shootdown (CPU, Hardware_Id : U64) return Boolean is
      pragma Unreferenced (CPU);
   begin
      if Hardware_Id > 1023 then return False; end if;
      Write_IOCSR (16#1040#, 16#8000_0001# or U32 (Hardware_Id) * 2 ** 16);
      return True;
   end Send_Shootdown;
   function Block_Supported return Boolean is (Core_ID < 4);
   function Block_Uses_Line return Boolean is (False);
   procedure Block_Connect_Line (Config, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (Config, Hardware_Id);
   begin
      Result := Unsupported;
   end Block_Connect_Line;
   function Block_Controller_Address return U64 is (0);
   function Block_Is_Destination return Boolean is (Core_ID = Destination);
   procedure Block_Message (Address : out U64; Data : out U32) is
      Target : U32;
   begin
      Destination := Core_ID;
      Target := 2 ** Natural (Destination);
      Write_IOCSR (Enable, Read_IOCSR (Enable) and not U32 (1));
      Write_IOCSR (Pending, 1);
      Write_IOCSR (IP_Map, (Read_IOCSR (IP_Map) and not U32 (16#FF00#)) or 16#0100#);
      Write_IOCSR (Core_Map, (Read_IOCSR (Core_Map) and not U32 (16#FF#)) or Target);
      CPU.Fence;
      Write_IOCSR (Enable, Read_IOCSR (Enable) or 1);
      Enable_Extioi;
      Address := MSI_Doorbell;
      Data := Vector;
   end Block_Message;
   procedure Block_Acknowledge is
   begin
      Write_IOCSR (Pending, 1);
      CPU.Fence;
   end Block_Acknowledge;
   procedure Block_Wait_Window is
   begin
      Wait_Window;
   end Block_Wait_Window;
   function Dispatch return U64 with Export, Convention => C, External_Name => "axiom_loongarch_block_irq";
   function Dispatch return U64 is
   begin
      return (if (Read_IOCSR (Pending) and 1) /= 0 then Block_Handler else 0);
   end Dispatch;
end AxiomOS.HAL.Interrupts;
