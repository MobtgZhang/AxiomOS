with AxiomOS.Memory.Physical;
package AxiomOS.Drivers.Virtio_Entropy is
   subtype Sample is Bytes (0 .. 31);
   function Common_Address return U64;
   function Notify_Address return U64;
   function Interrupt_Table_Address return U64;
   function Interrupt_Status_Address return U64;
   procedure Start (Config : U64; Pages : in out Memory.Physical.Allocator; Result : out Status);
   procedure Enable_Interrupts (Hardware_Id : U64; Result : out Status);
   procedure Read (Data : out Sample; Count : out Natural; Result : out Status);
   procedure Stop (Pages : in out Memory.Physical.Allocator; Result : out Status);
end AxiomOS.Drivers.Virtio_Entropy;
